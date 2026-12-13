defmodule MosaIde.DebugSession do
  @moduledoc """
  Elixir の `Port` と `GenServer` を用いて、ローカルの `mosa` インタプリタ上で
  ステップ実行・対話デバッグセッションを制御するモジュールです。

  ## 実行プロトコルとクリーン再起動方針
  - `MosaIde.Session`（単発クエリ実行）とは独立し、デバッガの対話プロンプト（`呼出:` / `Call:` 等の
    `" ? "` 停止や選択点待機）を状態機械（`:idle` / `:paused` / `:awaiting_choice` / `:completed` /
    `:aborted`）として管理します。
  - `start_trace/4` はまず `main.pl` へコードを書き出して `consult('main.pl').` を実行し、
    成功後に `trace, (<Goal>).` を送信してトレースを開始します。
  - 完了はトップレベルの応答と直後のプロンプトの組で判定します。通常出力が応答と
    プロンプトの両方を完全に再現した場合は、同一の出力ストリーム上では区別できません。
  - 前回のトレースで残った `[trace]` モード・スパイポイント・`assertz/1` 等の副作用を確実に
    遮断するため、2 回目以降の `start_trace/4` 実行時は内部的に `mosa` プロセスをクリーン再起動します。

  ## 選択点待機の判定（`choice_settle_ms`）
  複数解を持つゴールでは、`mosa` が `"X = 1"` や `"true"` をピリオド・改行なしで出力して
  `;` または Enter の入力を待ち受けます。改行なしの出力が `:choice_settle_ms`（既定 100ms）静止したら、
  クエリから抽出した自由変数情報と出力を `TraceParser.choice_prompt?/2` で照合し、
  一致した場合のみ選択点待機（`:awaiting_choice`）へ遷移します。
  万一 `:awaiting_choice` へ遷移した後に遅れて `mosa` から追加出力を受信した場合は、状態不整合を防ぐため
  プロセスを再起動して `:idle` へ復帰します。

  ## 標準入力待機述語の制限
  `mosa` デバッガのコマンド入力と同一の標準入力パイプを共有するため、`read/1` や `get_char/1` 等の
  標準入力待機述語による対話入力には対応していません。これらの述語が入力待ちで停止し続ける場合は、
  操作タイムアウトにより強制停止および自動再起動で復帰します。
  """

  use GenServer, restart: :temporary

  require Logger

  alias MosaIde.{ProcessHelper, QueryNormalizer, TraceParser}

  @default_timeout 5_000
  @default_startup_timeout 3_000
  @default_choice_settle_ms 100
  @default_max_output_bytes 1_048_576
  @default_heap_max_mib 256
  @default_lang "ja_JP.UTF-8"
  @consult_filename "main.pl"
  @repl_prompts ["?- ", "[debug] ?- ", "[trace] ?- "]
  @repl_errors [
    "構文エラー:",
    "Syntax error:",
    "警告: ゴールは例外を送出しました:",
    "Warning: goal raised exception:",
    "ヒープが上限",
    "The heap reached its limit"
  ]

  @paused_commands %{
    creep: "c",
    skip: "s",
    leap: "l",
    fail: "f",
    retry: "r",
    nodebug: "n",
    abort: "a",
    goals: "g",
    write: "w"
  }

  @all_commands Map.keys(@paused_commands) ++ [:next_solution, :accept_solution]

  @type phase :: :idle | :paused | :awaiting_choice | :completed | :aborted

  @type command ::
          :creep
          | :skip
          | :leap
          | :fail
          | :retry
          | :nodebug
          | :abort
          | :goals
          | :write
          | :next_solution
          | :accept_solution

  @type step_result :: %{
          status: :paused | :awaiting_choice | :completed | :aborted,
          entries: [TraceParser.trace_entry()],
          current_entry: TraceParser.trace_entry() | nil,
          consult_output: String.t(),
          output: String.t(),
          output_lines: [String.t()],
          goal_stack: [TraceParser.goal_frame()],
          prompt: TraceParser.prompt_mode() | nil
        }

  @typep current_op :: %{
           seq: pos_integer(),
           from: GenServer.from(),
           stage: :consult | :start_trace | :step,
           command: command() | nil,
           echo: String.t(),
           trace_cmd: String.t() | nil,
           consult_output: String.t(),
           deadline: integer(),
           buffer: binary(),
           previous_line_start: non_neg_integer(),
           line_start: non_neg_integer(),
           timer_ref: reference(),
           choice_timer_ref: reference() | nil
         }

  defstruct [
    :mosa_bin,
    :lang,
    :default_timeout,
    :startup_timeout,
    :choice_settle_ms,
    :max_output_bytes,
    :heap_max_mib,
    :work_dir,
    :own_work_dir?,
    :port,
    :os_pid,
    :owner_ref,
    phase: :idle,
    dirty?: false,
    query_vars: nil,
    seq: 0,
    current: nil
  ]

  @type t :: %__MODULE__{
          mosa_bin: String.t(),
          lang: String.t(),
          default_timeout: pos_integer(),
          startup_timeout: pos_integer(),
          choice_settle_ms: pos_integer(),
          max_output_bytes: pos_integer(),
          heap_max_mib: pos_integer(),
          work_dir: String.t(),
          own_work_dir?: boolean(),
          port: port() | nil,
          os_pid: non_neg_integer() | nil,
          owner_ref: reference() | nil,
          phase: phase(),
          dirty?: boolean(),
          query_vars: [String.t()] | nil,
          seq: non_neg_integer(),
          current: current_op() | nil
        }

  @doc """
  `MosaIde.DebugSession` プロセスをリンク付きで起動します。

  ## オプション
  - `:name` - GenServer に登録する名前
  - `:owner` - セッションを所有するプロセスの PID（指定時はオーナー終了時に自動停止）
  - `:mosa_bin` - `mosa` 実行ファイルまたはディレクトリパス（省略時は `MosaIde.MosaBin.resolve/0`）
  - `:lang` - サブプロセスへ渡す `LANG` 環境変数（既定 `"ja_JP.UTF-8"`）
  - `:timeout` - 各操作の既定タイムアウト（正の整数ミリ秒、既定 `5_000`）
  - `:startup_timeout` - バージョン確認と初期プロンプト待機の合計タイムアウト（正の整数ミリ秒、既定 `3_000`）
  - `:choice_settle_ms` - 選択点出力が静止したと判定する待機時間（正の整数ミリ秒、既定 `100`）
  - `:max_output_bytes` - 1 ステップあたりの最大出力バイト数（正の整数、既定 `1_048_576`）
    送信エコーと末尾の REPL プロンプトを除き、トレース行を含む本文に適用します。
    トレース開始時は読み込み出力と区切り改行も含めます。
  - `:heap_max_mib` - `mosa --heap-max` に渡すヒープ上限 MiB（正の整数、既定 `256`）
  - `:work_dir` - `mosa` を実行する作業ディレクトリ（省略時は一時ディレクトリを自動作成し終了時に削除）
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.fetch(opts, :name) do
      {:ok, name} when not is_nil(name) ->
        GenServer.start_link(__MODULE__, opts, name: name)

      _ ->
        GenServer.start_link(__MODULE__, opts)
    end
  end

  @doc """
  `MosaIde.DebugSession` プロセスを呼び出し元とリンクせずに起動します。

  LiveView など `trap_exit` を有効にしない親プロセスから利用する場合は、
  `:owner` オプションと併用して自動停止を有効にしてください。
  """
  @spec start(keyword()) :: GenServer.on_start()
  def start(opts \\ []) do
    case Keyword.fetch(opts, :name) do
      {:ok, name} when not is_nil(name) ->
        GenServer.start(__MODULE__, opts, name: name)

      _ ->
        GenServer.start(__MODULE__, opts)
    end
  end

  @doc """
  ソースコードを読み込んだうえで指定クエリのトレース実行を開始し、最初の停止点または完了結果を返します。

  2 回目以降の呼び出しでは既存の副作用を取り除くため、セッション内部で `mosa` をクリーン再起動します。
  `:work_dir` を明示指定したセッションでは外部ディレクトリ保護のため `{:error, :external_work_dir}` を返します。
  """
  @spec start_trace(GenServer.server(), String.t(), String.t(), keyword()) ::
          {:ok, step_result()} | {:error, term()}
  def start_trace(server, source_code, query_string, opts \\ [])
      when is_binary(source_code) and is_binary(query_string) and is_list(opts) do
    with {:ok, timeout} <- validate_timeout(Keyword.get(opts, :timeout)),
         :ok <- ProcessHelper.validate_source_code(source_code),
         {:ok, normalized_query} <- QueryNormalizer.normalize(query_string) do
      safe_call(
        server,
        {:start_trace, source_code, normalized_query, timeout},
        {:error, :not_running}
      )
    end
  end

  @doc """
  一時停止中（`:paused`）または選択点待機中（`:awaiting_choice`）のデバッグセッションへコマンドを送信します。

  ## 受理コマンド
  - `:paused`: `:creep`, `:skip`, `:leap`, `:fail`, `:retry`, `:nodebug`, `:abort`, `:goals`, `:write`
  - `:awaiting_choice`: `:next_solution`（`;`）, `:accept_solution`（確定）, `:abort`（強制停止＋再起動）
  """
  @spec step(GenServer.server(), command(), keyword()) :: {:ok, step_result()} | {:error, term()}
  def step(server, command, opts \\ []) when is_list(opts) do
    with {:ok, timeout} <- validate_timeout(Keyword.get(opts, :timeout)),
         :ok <- validate_command(command) do
      safe_call(server, {:step, command, timeout}, {:error, :not_running})
    end
  end

  @doc """
  実行中の `mosa` プロセスを強制終了して再起動し、デバッグセッション状態を `:idle` へ初期化します。
  """
  @spec reset(GenServer.server()) :: :ok | {:error, term()}
  def reset(server) do
    safe_call(server, :reset, {:error, :not_running})
  end

  @doc """
  現在のセッションフェーズ（`:idle` / `:paused` / `:awaiting_choice` / `:completed` / `:aborted`）を返します。
  停止済みの場合は `:not_running` を返します。
  """
  @spec phase(GenServer.server()) :: phase() | :not_running
  def phase(server) do
    safe_call(server, :phase, :not_running)
  end

  @doc """
  現在コマンドやトレースを処理中であれば `true`、待機中または停止済みであれば `false` を返します。
  """
  @spec busy?(GenServer.server()) :: boolean()
  def busy?(server) do
    safe_call(server, :busy?, false)
  end

  @doc """
  現在稼働中の `mosa` プロセスの OS PID を返します。停止済みの場合は `nil` を返します。
  """
  @spec os_pid(GenServer.server()) :: non_neg_integer() | nil
  def os_pid(server) do
    safe_call(server, :os_pid, nil)
  end

  @doc """
  割り当てられている作業ディレクトリパスを返します。停止済みの場合は `nil` を返します。
  """
  @spec work_dir(GenServer.server()) :: String.t() | nil
  def work_dir(server) do
    safe_call(server, :work_dir, nil)
  end

  @doc """
  デバッグセッションを正常終了します。すでに停止している場合も `:ok` を返します。
  """
  @spec stop(GenServer.server()) :: :ok
  def stop(server) do
    try do
      GenServer.stop(server, :normal, :infinity)
    catch
      :exit, _reason -> :ok
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, lang} <- ProcessHelper.validate_lang(Keyword.get(opts, :lang, @default_lang)),
         {:ok, default_timeout} <-
           ProcessHelper.fetch_pos_integer(opts, :timeout, @default_timeout),
         {:ok, startup_timeout} <-
           ProcessHelper.fetch_pos_integer(opts, :startup_timeout, @default_startup_timeout),
         {:ok, choice_settle_ms} <-
           ProcessHelper.fetch_pos_integer(opts, :choice_settle_ms, @default_choice_settle_ms),
         {:ok, max_output_bytes} <-
           ProcessHelper.fetch_pos_integer(opts, :max_output_bytes, @default_max_output_bytes),
         {:ok, heap_max_mib} <-
           ProcessHelper.fetch_pos_integer(opts, :heap_max_mib, @default_heap_max_mib),
         {:ok, owner} <- ProcessHelper.validate_owner(Keyword.get(opts, :owner)),
         {:ok, mosa_bin} <- ProcessHelper.resolve_mosa_bin(opts),
         {:ok, work_dir, own_work_dir?} <-
           ProcessHelper.prepare_work_dir(opts, "mosa_ide_debug") do
      owner_ref = if is_pid(owner), do: Process.monitor(owner), else: nil

      state = %__MODULE__{
        mosa_bin: mosa_bin,
        lang: lang,
        default_timeout: default_timeout,
        startup_timeout: startup_timeout,
        choice_settle_ms: choice_settle_ms,
        max_output_bytes: max_output_bytes,
        heap_max_mib: heap_max_mib,
        work_dir: work_dir,
        own_work_dir?: own_work_dir?,
        owner_ref: owner_ref
      }

      {:ok, state, {:continue, :boot_mosa}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:boot_mosa, state) do
    deadline = System.monotonic_time(:millisecond) + state.startup_timeout

    with :ok <- ProcessHelper.verify_mosa_version(state.mosa_bin, deadline),
         {:ok, port, os_pid} <- ProcessHelper.open_mosa_port(state, deadline) do
      {:noreply, %{state | port: port, os_pid: os_pid}}
    else
      {:error, reason} ->
        {:stop, reason, state}
    end
  end

  @impl true
  def handle_call({:start_trace, _source, _query, _timeout}, _from, %{current: current} = state)
      when not is_nil(current) do
    {:reply, {:error, :busy}, state}
  end

  def handle_call(
        {:start_trace, _source, _query, _timeout},
        _from,
        %{own_work_dir?: false} = state
      ) do
    {:reply, {:error, :external_work_dir}, state}
  end

  def handle_call({:start_trace, source_code, normalized_query, timeout_opt}, from, state) do
    case ensure_clean_process(state) do
      {:ok, clean_state} ->
        begin_trace(clean_state, from, source_code, normalized_query, timeout_opt)

      {:error, reason, failed_state} ->
        {:stop, {:restart_failed, reason}, {:error, reason}, failed_state}
    end
  end

  def handle_call({:step, _command, _timeout}, _from, %{current: current} = state)
      when not is_nil(current) do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:step, command, timeout_opt}, from, %{phase: :paused} = state) do
    case Map.fetch(@paused_commands, command) do
      {:ok, cmd_echo} ->
        dispatch_step(state, from, command, cmd_echo, timeout_opt)

      :error ->
        {:reply, {:error, {:invalid_command, command, :paused}}, state}
    end
  end

  def handle_call({:step, :next_solution, timeout_opt}, from, %{phase: :awaiting_choice} = state) do
    dispatch_step(state, from, :next_solution, ";", timeout_opt)
  end

  def handle_call(
        {:step, :accept_solution, timeout_opt},
        from,
        %{phase: :awaiting_choice} = state
      ) do
    dispatch_step(state, from, :accept_solution, "", timeout_opt)
  end

  def handle_call({:step, :abort, _timeout_opt}, _from, %{phase: :awaiting_choice} = state) do
    # 選択点待機中の "a" はデバッガ中断にならず不正入力となるため、強制停止・クリーン再起動で中断する
    ProcessHelper.force_stop_port(state.port, state.os_pid)

    result = %{
      status: :aborted,
      entries: [],
      current_entry: nil,
      consult_output: "",
      output: "",
      output_lines: [],
      goal_stack: [],
      prompt: nil
    }

    case open_mosa_port(state) do
      {:ok, new_port, new_os_pid} ->
        next_state = %{
          state
          | port: new_port,
            os_pid: new_os_pid,
            current: nil,
            phase: :aborted,
            dirty?: false,
            query_vars: nil
        }

        {:reply, {:ok, result}, next_state}

      {:error, reason} ->
        failed_state = %{
          state
          | port: nil,
            os_pid: nil,
            current: nil,
            phase: :idle,
            dirty?: false,
            query_vars: nil
        }

        {:stop, {:restart_failed, reason}, {:error, reason}, failed_state}
    end
  end

  def handle_call({:step, command, _timeout_opt}, _from, %{phase: :awaiting_choice} = state) do
    if command in @all_commands do
      {:reply, {:error, {:invalid_command, command, :awaiting_choice}}, state}
    else
      {:reply, {:error, :invalid_command}, state}
    end
  end

  def handle_call({:step, command, _timeout_opt}, _from, %{phase: phase} = state) do
    if command in @all_commands do
      {:reply, {:error, {:invalid_state, phase}}, state}
    else
      {:reply, {:error, :invalid_command}, state}
    end
  end

  def handle_call(:reset, _from, state) do
    if state.current do
      cancel_op_timers(state.current)
      GenServer.reply(state.current.from, {:error, :reset})
    end

    if state.own_work_dir? do
      _ = File.rm(Path.join(state.work_dir, @consult_filename))
    end

    ProcessHelper.force_stop_port(state.port, state.os_pid)
    restart_mosa_reply(%{state | phase: :idle, dirty?: false, query_vars: nil}, :ok)
  end

  def handle_call(:phase, _from, state) do
    {:reply, state.phase, state}
  end

  def handle_call(:busy?, _from, state) do
    {:reply, not is_nil(state.current), state}
  end

  def handle_call(:os_pid, _from, state) do
    {:reply, state.os_pid, state}
  end

  def handle_call(:work_dir, _from, state) do
    {:reply, state.work_dir, state}
  end

  @impl true
  def handle_info({port, {:data, _chunk}}, %{port: active_port} = state)
      when port != active_port do
    {:noreply, state}
  end

  def handle_info(
        {port, {:data, chunk}},
        %{port: port, current: nil, phase: :awaiting_choice} = state
      )
      when byte_size(chunk) > 0 do
    Logger.warning("MosaIde.DebugSession で選択点待機中に想定外の出力を受信したため、デバッグセッションを再起動して再同期します")
    ProcessHelper.force_stop_port(state.port, state.os_pid)
    restart_mosa_noreply(%{state | phase: :idle, dirty?: false, query_vars: nil})
  end

  def handle_info({_port, {:data, _chunk}}, %{current: nil} = state) do
    {:noreply, state}
  end

  def handle_info({port, {:data, chunk}}, %{port: port, current: current} = state) do
    # 連結前の受信バッファ保護。改行やプロンプト用の余裕は本文の上限には含めない。
    max_buffer_bytes = state.max_output_bytes + byte_size(current.echo) + 128

    cond do
      # 大量の Port メッセージが :op_timeout より先に並ぶことがある。
      expired?(current) ->
        fail_operation(current, state, :timeout)

      byte_size(current.buffer) + byte_size(chunk) > max_buffer_bytes ->
        fail_operation(current, state, :output_overflow)

      true ->
        cancel_choice_timer(current.choice_timer_ref)
        current = append_chunk(current, chunk)

        cond do
          prompt_or_pause?(current, state.query_vars) ->
            process_received_buffer(current, state, current.stage)

          pending_output_overflow?(current, state) ->
            fail_operation(current, state, :output_overflow)

          true ->
            await_more_output(current, state)
        end
    end
  end

  def handle_info({:choice_settle, seq, expected_size}, %{current: %{seq: seq} = current} = state)
      when byte_size(current.buffer) == expected_size do
    current = %{current | choice_timer_ref: nil}

    cond do
      expired?(current) ->
        fail_operation(current, state, :timeout)

      TraceParser.choice_prompt?(last_line(current), vars: state.query_vars) ->
        process_received_buffer(current, state, :awaiting_choice)

      true ->
        {:noreply, %{state | current: current}}
    end
  end

  def handle_info({:choice_settle, _stale_seq, _size}, state) do
    {:noreply, state}
  end

  def handle_info({:op_timeout, seq}, %{current: %{seq: seq} = current} = state) do
    fail_operation(current, state, :timeout)
  end

  def handle_info({:op_timeout, _stale_seq}, state) do
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, _status}}, %{port: active_port} = state)
      when port != active_port do
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    if state.current do
      cancel_op_timers(state.current)
      GenServer.reply(state.current.from, {:error, {:process_exited, status}})
    end

    ProcessHelper.safe_close_port(state.port)
    restart_mosa_noreply(%{state | phase: :idle, dirty?: false, query_vars: nil})
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{owner_ref: ref} = state)
      when is_reference(ref) do
    {:stop, :normal, state}
  end

  def handle_info(_other, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if is_reference(state.owner_ref) do
      Process.demonitor(state.owner_ref, [:flush])
    end

    if state.current do
      cancel_op_timers(state.current)
    end

    ProcessHelper.force_stop_port(state.port, state.os_pid)

    if state.own_work_dir? and is_binary(state.work_dir) do
      File.rm_rf(state.work_dir)
    end

    :ok
  end

  # 既に使用済みのセッションであれば、前回の trace / spy / assertz 等を残さないよう新プロセスへ入れ替える
  defp ensure_clean_process(%{dirty?: false, phase: :idle} = state) do
    {:ok, state}
  end

  defp ensure_clean_process(state) do
    ProcessHelper.force_stop_port(state.port, state.os_pid)

    case open_mosa_port(state) do
      {:ok, new_port, new_os_pid} ->
        {:ok,
         %{
           state
           | port: new_port,
             os_pid: new_os_pid,
             current: nil,
             phase: :idle,
             dirty?: false,
             query_vars: nil
         }}

      {:error, reason} ->
        {:error, reason,
         %{
           state
           | port: nil,
             os_pid: nil,
             current: nil,
             phase: :idle,
             dirty?: false,
             query_vars: nil
         }}
    end
  end

  defp begin_trace(state, from, source_code, normalized_query, timeout_opt) do
    path = Path.join(state.work_dir, @consult_filename)

    case File.write(path, source_code) do
      :ok ->
        effective_timeout = effective_timeout(timeout_opt, state.default_timeout)
        deadline = System.monotonic_time(:millisecond) + effective_timeout
        goal_body = extract_goal_body(normalized_query)
        query_vars = TraceParser.extract_query_variables(normalized_query)
        consult_echo = "consult('#{@consult_filename}')."
        trace_cmd = "trace, (#{goal_body})."

        case ProcessHelper.send_port_command(state.port, consult_echo <> "\n") do
          :ok ->
            next_seq = state.seq + 1
            timer_ref = Process.send_after(self(), {:op_timeout, next_seq}, effective_timeout)

            current = %{
              seq: next_seq,
              from: from,
              stage: :consult,
              command: nil,
              echo: consult_echo,
              trace_cmd: trace_cmd,
              consult_output: "",
              deadline: deadline,
              buffer: "",
              previous_line_start: 0,
              line_start: 0,
              timer_ref: timer_ref,
              choice_timer_ref: nil
            }

            {:noreply,
             %{state | seq: next_seq, current: current, dirty?: true, query_vars: query_vars}}

          {:error, :not_running} ->
            ProcessHelper.safe_close_port(state.port)

            restart_mosa_reply(
              %{state | phase: :idle, dirty?: false, query_vars: nil},
              {:error, :not_running}
            )
        end

      {:error, reason} ->
        {:reply, {:error, {:write_failed, reason}}, state}
    end
  end

  defp dispatch_step(state, from, command, cmd_echo, timeout_opt) do
    effective_timeout = effective_timeout(timeout_opt, state.default_timeout)
    deadline = System.monotonic_time(:millisecond) + effective_timeout

    case ProcessHelper.send_port_command(state.port, cmd_echo <> "\n") do
      :ok ->
        next_seq = state.seq + 1
        timer_ref = Process.send_after(self(), {:op_timeout, next_seq}, effective_timeout)

        current = %{
          seq: next_seq,
          from: from,
          stage: :step,
          command: command,
          echo: cmd_echo,
          trace_cmd: nil,
          consult_output: "",
          deadline: deadline,
          buffer: "",
          previous_line_start: 0,
          line_start: 0,
          timer_ref: timer_ref,
          choice_timer_ref: nil
        }

        {:noreply, %{state | seq: next_seq, current: current}}

      {:error, :not_running} ->
        ProcessHelper.safe_close_port(state.port)

        restart_mosa_reply(
          %{state | phase: :idle, dirty?: false, query_vars: nil},
          {:error, :not_running}
        )
    end
  end

  # 新着分だけで末尾2行の開始位置を更新する。チャンクをまたいだ CRLF も1改行として扱う。
  defp append_chunk(current, chunk) do
    offset = byte_size(current.buffer)
    buffer = current.buffer <> chunk
    starts = {current.previous_line_start, current.line_start}

    {previous, start} =
      chunk
      |> :binary.matches(["\r", "\n"])
      |> Enum.reduce(starts, fn {pos, 1}, {prev, start} ->
        index = offset + pos

        if index > 0 and binary_part(buffer, index - 1, 2) == "\r\n" do
          {prev, index + 1}
        else
          {start, index + 1}
        end
      end)

    %{
      current
      | buffer: buffer,
        previous_line_start: previous,
        line_start: start,
        choice_timer_ref: nil
    }
  end

  defp last_line(%{buffer: buffer, line_start: start}) do
    binary_part(buffer, start, byte_size(buffer) - start)
  end

  # プロンプトだけでは write/1 の出力と区別できない。確認コマンドを先送りすると
  # デバッガの入力や選択点の確定に使われるため、直前行のトップレベル応答も照合する。
  defp prompt_or_pause?(current, vars) do
    case last_line(current) do
      prompt when prompt in @repl_prompts ->
        terminal_response?(current, vars)

      line ->
        String.ends_with?(line, [" ? ", " ?"]) and
          TraceParser.parse_chunk(line).leashed_entry != nil
    end
  end

  # 直前行がコマンドのエコーだけの場合、まだ応答を受信していない。
  defp terminal_response?(%{previous_line_start: 0}, _vars), do: false

  defp terminal_response?(current, vars) do
    start = current.previous_line_start

    line =
      current.buffer
      |> binary_part(start, current.line_start - start - 1)
      |> String.replace_suffix("\r", "")

    # 改行なしの標準出力と応答が同一行になることがある。
    String.ends_with?(line, ["true.", "false."]) or
      (current.command == :accept_solution and line in [".", " ."]) or
      current.command == :abort or
      (current.stage != :consult and binding_response?(line, vars)) or
      String.contains?(line, @repl_errors)
  end

  defp binding_response?(line, [first | _]) do
    String.ends_with?(line, ".") and String.contains?(line, first <> " = ")
  end

  defp binding_response?(_line, _vars), do: false

  defp await_more_output(current, state) do
    if current.stage != :consult and current.line_start < byte_size(current.buffer) do
      ref =
        Process.send_after(
          self(),
          {:choice_settle, current.seq, byte_size(current.buffer)},
          state.choice_settle_ms
        )

      {:noreply, %{state | current: %{current | choice_timer_ref: ref}}}
    else
      {:noreply, %{state | current: current}}
    end
  end

  defp remaining_output_bytes(%{consult_output: ""}, state), do: state.max_output_bytes

  defp remaining_output_bytes(current, state) do
    state.max_output_bytes - byte_size(current.consult_output) - 1
  end

  # 上限付近だけ本文を取り出す。最終行が分割受信中のプロンプトなら、
  # その直前の改行までは確定した出力に含めず、続きの到着を待つ。
  defp pending_output_overflow?(current, state) do
    remaining = remaining_output_bytes(current, state)

    with true <- byte_size(current.buffer) > remaining + byte_size(current.echo) + 1,
         {:ok, body} <- strip_echo(current),
         true <- byte_size(body) > remaining do
      tail = last_line(current)

      tail in @repl_prompts or byte_size(body) - byte_size(tail) - 1 > remaining or
        not Enum.any?(@repl_prompts, &String.starts_with?(&1, tail))
    else
      _ -> false
    end
  end

  defp process_received_buffer(current, state, stage) do
    case strip_echo(current) do
      :awaiting_echo ->
        {:noreply, %{state | current: current}}

      {:ok, raw_body} ->
        body = ProcessHelper.sanitize_utf8(raw_body)
        payload = extract_body_before_prompt(body)

        if byte_size(payload) > remaining_output_bytes(current, state) do
          fail_operation(current, state, :output_overflow)
        else
          handle_parsed_chunk(stage, current, payload, TraceParser.parse_chunk(body), state)
        end
    end
  end

  defp handle_parsed_chunk(:awaiting_choice, current, _body, parsed, state) do
    finish_step(current, state, :awaiting_choice, parsed)
  end

  defp handle_parsed_chunk(:consult, current, body, parsed, state) do
    cond do
      parsed.prompt != nil ->
        Process.cancel_timer(current.timer_ref)
        handle_consult_completion(current, body, state)

      parsed.leashed_entry != nil ->
        reason = {:consult_failed, "読み込み中にデバッガが停止したため中断しました。ディレクティブ内の trace/0 等を取り除いてください。"}
        fail_operation(current, state, reason)

      true ->
        {:noreply, %{state | current: current}}
    end
  end

  defp handle_parsed_chunk(stage, current, _body, parsed, state)
       when stage in [:start_trace, :step] do
    cond do
      parsed.prompt != nil ->
        status = if current.command == :abort, do: :aborted, else: :completed
        finish_step(current, state, status, parsed)

      parsed.leashed_entry != nil ->
        finish_step(current, state, :paused, parsed)

      true ->
        await_more_output(current, state)
    end
  end

  defp finish_step(current, state, status, parsed) do
    {entries, goal_stack, raw_lines} =
      if status == :paused do
        build_paused_details(current.command, parsed)
      else
        {parsed.entries, [], parsed.output_lines}
      end

    output_lines = prepend_consult_output(raw_lines, current.consult_output)

    result = %{
      status: status,
      entries: entries,
      current_entry: parsed.leashed_entry,
      consult_output: current.consult_output,
      output: Enum.join(output_lines, "\n"),
      output_lines: output_lines,
      goal_stack: goal_stack,
      prompt: parsed.prompt
    }

    # 最終チャンクの解析・整形中に期限を超過した場合も成功として返さない。
    if expired?(current) do
      fail_operation(current, state, :timeout)
    else
      cancel_op_timers(current)
      GenServer.reply(current.from, {:ok, result})
      query_vars = if status in [:paused, :awaiting_choice], do: state.query_vars
      {:noreply, %{state | current: nil, phase: status, query_vars: query_vars}}
    end
  end

  defp handle_consult_completion(current, consult_body, state) do
    case ProcessHelper.format_consult_reply(consult_body) do
      {:ok, consult_output} ->
        remaining_ms = current.deadline - System.monotonic_time(:millisecond)

        if remaining_ms <= 0 do
          fail_operation(current, state, :timeout)
        else
          start_trace_phase(current, consult_output, remaining_ms, state)
        end

      {:error, _reason} = error ->
        GenServer.reply(current.from, error)
        {:noreply, %{state | current: nil, phase: :idle, query_vars: nil}}
    end
  end

  defp start_trace_phase(current, consult_output, remaining_ms, state) do
    trace_cmd = current.trace_cmd

    case ProcessHelper.send_port_command(state.port, trace_cmd <> "\n") do
      :ok ->
        next_seq = state.seq + 1
        timer_ref = Process.send_after(self(), {:op_timeout, next_seq}, remaining_ms)

        next_current = %{
          seq: next_seq,
          from: current.from,
          stage: :start_trace,
          command: nil,
          echo: trace_cmd,
          trace_cmd: nil,
          consult_output: consult_output,
          deadline: current.deadline,
          buffer: "",
          previous_line_start: 0,
          line_start: 0,
          timer_ref: timer_ref,
          choice_timer_ref: nil
        }

        {:noreply, %{state | seq: next_seq, current: next_current}}

      {:error, :not_running} ->
        ProcessHelper.safe_close_port(state.port)
        GenServer.reply(current.from, {:error, :not_running})
        restart_mosa_noreply(%{state | phase: :idle, dirty?: false, query_vars: nil})
    end
  end

  # g / w コマンドは現在停止中ポートを再表示するだけのため、トレース履歴の重複追加を抑止する
  defp build_paused_details(:goals, parsed) do
    goal_stack =
      parsed.output_lines
      |> Enum.join("\n")
      |> TraceParser.parse_goal_stack()

    filtered_lines = Enum.reject(parsed.output_lines, &(TraceParser.parse_goal_stack(&1) != []))
    {[], goal_stack, filtered_lines}
  end

  defp build_paused_details(:write, parsed) do
    {[], [], parsed.output_lines}
  end

  defp build_paused_details(_command, parsed) do
    {parsed.entries, [], parsed.output_lines}
  end

  defp prepend_consult_output(output_lines, ""), do: output_lines

  defp prepend_consult_output(output_lines, consult_output) do
    String.split(consult_output, "\n") ++ output_lines
  end

  defp extract_body_before_prompt(body) do
    case TraceParser.detect_prompt(body) do
      {:ok, _mode, before_prompt} -> before_prompt
      :nomatch -> body
    end
  end

  # MOSA_TRANSCRIPT=1 が出力する送信行エコーを先頭から除去する（`;` は `\n\n` までエコーされる）
  # マルチバイト UTF-8 の途中でチャンク分割されてもバイト長が膨張しないよう、
  # 改行正規化のみの生バイナリでエコー照合を行い、本文切り出し後に UTF-8 サニタイズする
  defp strip_echo(%{buffer: buffer, echo: echo, command: command}) do
    norm_raw =
      buffer
      |> :binary.replace("\r\n", "\n", [:global])
      |> :binary.replace("\r", "\n", [:global])

    expected = echo <> "\n"
    expected_len = byte_size(expected)

    cond do
      byte_size(norm_raw) < expected_len ->
        :awaiting_echo

      command == :next_solution and ProcessHelper.binary_starts_with?(norm_raw, ";\n\n") ->
        {:ok, binary_part(norm_raw, 3, byte_size(norm_raw) - 3)}

      ProcessHelper.binary_starts_with?(norm_raw, expected) ->
        {:ok, binary_part(norm_raw, expected_len, byte_size(norm_raw) - expected_len)}

      true ->
        {:ok, norm_raw}
    end
  end

  defp extract_goal_body(normalized_query) do
    if String.ends_with?(normalized_query, ".") do
      binary_part(normalized_query, 0, byte_size(normalized_query) - 1)
    else
      normalized_query
    end
  end

  defp expired?(current), do: System.monotonic_time(:millisecond) >= current.deadline

  defp fail_operation(current, state, reason) do
    cancel_op_timers(current)
    ProcessHelper.force_stop_port(state.port, state.os_pid)
    GenServer.reply(current.from, {:error, reason})
    restart_mosa_noreply(%{state | phase: :idle, dirty?: false, query_vars: nil})
  end

  defp cancel_op_timers(current) do
    Process.cancel_timer(current.timer_ref)
    cancel_choice_timer(current.choice_timer_ref)
  end

  defp cancel_choice_timer(nil), do: :ok
  defp cancel_choice_timer(ref) when is_reference(ref), do: Process.cancel_timer(ref)

  defp effective_timeout(t, _default) when is_integer(t) and t > 0, do: t
  defp effective_timeout(_nil_or_other, default), do: default

  defp validate_timeout(nil), do: {:ok, nil}
  defp validate_timeout(t) when is_integer(t) and t > 0, do: {:ok, t}
  defp validate_timeout(_invalid), do: {:error, :invalid_timeout}

  defp validate_command(command) when command in @all_commands, do: :ok
  defp validate_command(_invalid), do: {:error, :invalid_command}

  defp safe_call(server, request, fallback) do
    ProcessHelper.safe_call(server, request, fallback, "MosaIde.DebugSession")
  end

  defp restart_mosa_noreply(state) do
    case open_mosa_port(state) do
      {:ok, new_port, new_os_pid} ->
        {:noreply, %{state | port: new_port, os_pid: new_os_pid, current: nil}}

      {:error, reason} ->
        {:stop, {:restart_failed, reason}, %{state | port: nil, os_pid: nil, current: nil}}
    end
  end

  defp restart_mosa_reply(state, reply_value) do
    case open_mosa_port(state) do
      {:ok, new_port, new_os_pid} ->
        {:reply, reply_value, %{state | port: new_port, os_pid: new_os_pid, current: nil}}

      {:error, reason} ->
        reply = if reply_value == :ok, do: {:error, reason}, else: reply_value

        {:stop, {:restart_failed, reason}, reply, %{state | port: nil, os_pid: nil, current: nil}}
    end
  end

  defp open_mosa_port(%__MODULE__{startup_timeout: startup_timeout} = state) do
    deadline = System.monotonic_time(:millisecond) + startup_timeout
    ProcessHelper.open_mosa_port(state, deadline)
  end
end
