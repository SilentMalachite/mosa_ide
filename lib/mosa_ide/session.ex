defmodule MosaIde.Session do
  @moduledoc """
  Elixir の `Port` と `GenServer` を用いてローカルの `mosa` プロセスを常駐制御するモジュールです。

  ## 実行プロトコルと `MOSA_TRANSCRIPT=1` への依存
  非 TTY パイプ経由でも対話 REPL モードを維持するため、Mosa マニュアル第 14 章で
  テスト用途として定義されている環境変数 `MOSA_TRANSCRIPT=1` を付与して起動し、
  クエリごとに一意なセンチネルマーカーを送信して出力境界を厳密に判定しています。
  この出力形式への依存を安全に管理するため、起動時に `mosa --version` で
  対応バージョン（`mosa 0.5.x`）であることを検証します。

  ## 標準入力待機述語の制限
  クエリ本体とセンチネルコマンドを同一の標準入力パイプへ連続送信する非対話実行方式のため、
  `read/1` や `get_char/1` 等の標準入力待機述語による対話入力には対応していません。
  これらの述語が入力待ちで待機し続ける場合は、クエリタイムアウトにより強制停止および自動再起動で復帰します。
  `debug/0` や `trace/0` によるプロンプトの変化には対応しますが、停止点での対話操作には
  `MosaIde.DebugSession` を使用してください。

  ## ライフサイクル・作業ディレクトリ・VM 強制終了時の制約
  LiveView ごとに動的に起動・終了される前提のため、`restart: :temporary` を既定としています。
  `:work_dir` を省略した場合はセッション専用の一時ディレクトリを自動作成して
  `mosa` の作業ディレクトリ（`:cd`）に割り当て、終了時に自動で削除します。

  通常の停止や Supervisor のシャットダウン時は `terminate/2` により `mosa` へ `SIGKILL` を送って
  確実に終了しますが、BEAM VM 自体が強制終了（`SIGKILL`・Ctrl+C 2 回・`:brutal_kill` 等）
  された場合は `terminate/2` が呼ばれません。無限ループ中の `mosa` は標準入力の EOF だけでは
  終了しないため、VM 強制終了時には OS プロセスが残存し得る点に注意してください
  （ヒープ使用量は `--heap-max` により上限保護されます）。
  """

  use GenServer, restart: :temporary

  alias MosaIde.{ProcessHelper, QueryNormalizer}

  @default_timeout 5_000
  @default_startup_timeout 3_000
  @default_max_output_bytes 1_048_576
  @default_heap_max_mib 256
  @default_lang "ja_JP.UTF-8"
  @consult_filename "main.pl"
  @repl_prompts ["?- ", "[debug] ?- ", "[trace] ?- "]

  @type command_kind :: :query | :consult

  @type query_state :: %{
          seq: pos_integer(),
          from: GenServer.from(),
          query: String.t(),
          kind: command_kind(),
          marker: String.t(),
          marker_cmd: String.t(),
          buffer: binary(),
          timer_ref: reference()
        }

  defstruct [
    :mosa_bin,
    :lang,
    :default_timeout,
    :startup_timeout,
    :max_output_bytes,
    :heap_max_mib,
    :work_dir,
    :own_work_dir?,
    :port,
    :os_pid,
    :owner_ref,
    seq: 0,
    current: nil
  ]

  @type t :: %__MODULE__{
          mosa_bin: String.t(),
          lang: String.t(),
          default_timeout: pos_integer(),
          startup_timeout: pos_integer(),
          max_output_bytes: pos_integer(),
          heap_max_mib: pos_integer(),
          work_dir: String.t(),
          own_work_dir?: boolean(),
          port: port() | nil,
          os_pid: non_neg_integer() | nil,
          owner_ref: reference() | nil,
          seq: non_neg_integer(),
          current: query_state() | nil
        }

  @doc """
  `MosaIde.Session` プロセスをリンク付きで起動します。

  オプション検証・実行ファイル解決・作業ディレクトリ準備は `init/1` で同期的に行うため、
  これらに失敗した場合は即座に `{:error, reason}` を返します。
  一方、`mosa --version` の確認および初期プロンプト待機は `handle_continue/2` で非同期に行うため、
  いったん `{:ok, pid}` を返した後に起動エラー（`{:unsupported_version, _}`, `:version_check_timeout`,
  `:startup_timeout`, `:startup_output_overflow`, `{:startup_exited, _}`, `{:spawn_failed, _}` 等）で
  プロセスが終了する場合があります。終了を検知する場合は `Process.monitor/1` を利用してください。

  ## オプション
  - `:name` - GenServer に登録する名前
  - `:owner` - セッションを所有するプロセスの PID（指定すると監視し、オーナー終了時に自動停止）
  - `:mosa_bin` - `mosa` 実行ファイルまたはディレクトリパス（省略時は `MosaIde.MosaBin.resolve/0`）
  - `:lang` - サブプロセスへ渡す `LANG` 環境変数（既定 `"ja_JP.UTF-8"`）
  - `:timeout` - クエリの既定タイムアウト（正の整数ミリ秒、既定 `5_000`）
  - `:startup_timeout` - バージョン確認と初期プロンプト待機の合計タイムアウト（正の整数ミリ秒、既定 `3_000`）
  - `:max_output_bytes` - 1 クエリあたりの最大出力バイト数（正の整数、既定 `1_048_576`）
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
  `MosaIde.Session` プロセスを呼び出し元とリンクせずに起動します。

  LiveView など `trap_exit` を有効にしない親プロセスからセッションを管理する場合に利用します。
  `:owner` オプションに呼び出し元 PID を渡すことで、オーナー終了時にも自動停止できます。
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
  常駐中の `mosa` プロセスに対して Prolog クエリを実行し、出力結果を返します。

  `MosaIde.QueryNormalizer.normalize/1` によるコメント除去・未閉じ検証・複数ゴール拒否・ピリオド補完を
  行った後に実行します。セッションがすでに停止している場合は `{:error, :not_running}` を返します。

  ## MVP における挙動上の仕様と状態保持
  - 1 回の呼び出しにつき 1 ゴールのみ受け付けます。文末ピリオドの後に 2 つ目以降のゴールがある場合は
    送信前に `{:error, :multiple_goals}` を返します。
  - 選択点を持つ複数解クエリ（例: `X = 1 ; X = 2.`）では、最初の 1 解のみを返して探索を終了します。
  - タイムアウト、未完了のまま出力上限を超過した暴走クエリ、またはプロセス異常終了が発生した場合は
    `mosa` プロセスを再起動するため、`assertz/1` や読み込み等で定義したセッション内の状態は失われます。
    なお、正常に完了してプロンプトへ戻ったクエリが出力上限を超過した場合は再起動せず状態を維持したまま
    `{:error, :output_overflow}` を返します。

  ## オプション
  - `:timeout` - このクエリに対するタイムアウト（正の整数ミリ秒、または省略/`nil`）
  """
  @spec query(GenServer.server(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def query(server, query_string, opts \\ []) when is_binary(query_string) and is_list(opts) do
    with {:ok, timeout} <- validate_query_timeout(Keyword.get(opts, :timeout)),
         {:ok, normalized} <- QueryNormalizer.normalize(query_string) do
      safe_call(server, {:query, normalized, timeout}, {:error, :not_running})
    end
  end

  @doc """
  Prolog ソースコードをセッションの作業ディレクトリへ書き出し、`mosa` に読み込み（`consult`）ます。

  同一ファイル名（`main.pl`）へ書き出して `consult/1` を実行するため、定義済み述語の上書きや
  削除された述語の反映を含めてセッション上のプログラムが最新状態へ更新されます。
  構文エラー等で読み込みに失敗した場合は `{:error, {:consult_failed, message}}` を返します。

  なお、`:work_dir` を明示指定したセッションでは外部ディレクトリ上の既存ファイル保護のため
  `{:error, :external_work_dir}` を返します。

  ## オプション
  - `:timeout` - この読み込み処理に対するタイムアウト（正の整数ミリ秒、または省略/`nil`）
  """
  @spec consult(GenServer.server(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def consult(server, source_code, opts \\ []) when is_binary(source_code) and is_list(opts) do
    with {:ok, timeout} <- validate_query_timeout(Keyword.get(opts, :timeout)),
         :ok <- ProcessHelper.validate_source_code(source_code) do
      safe_call(server, {:consult, source_code, timeout}, {:error, :not_running})
    end
  end

  @doc """
  実行中の `mosa` プロセスを強制終了して再起動し、インタプリタ状態を初期化します。

  クエリ実行中に呼び出した場合、待機中の呼び出し元には `{:error, :reset}` が返ります。
  セッションがすでに停止している場合は `{:error, :not_running}` を返します。
  """
  @spec reset(GenServer.server()) :: :ok | {:error, term()}
  def reset(server) do
    safe_call(server, :reset, {:error, :not_running})
  end

  @doc """
  現在クエリを実行中であれば `true`、待機中または停止済みであれば `false` を返します。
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
  `mosa` プロセスに割り当てられている作業ディレクトリパスを返します。停止済みの場合は `nil` を返します。
  """
  @spec work_dir(GenServer.server()) :: String.t() | nil
  def work_dir(server) do
    safe_call(server, :work_dir, nil)
  end

  @doc """
  セッションを正常終了します。すでに停止している場合も `:ok` を返します。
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
    # Supervisor / ExUnit 終了時に確実に terminate/2 を呼んで孤児プロセスと一時ディレクトリを片付ける
    Process.flag(:trap_exit, true)

    with {:ok, lang} <- ProcessHelper.validate_lang(Keyword.get(opts, :lang, @default_lang)),
         {:ok, default_timeout} <-
           ProcessHelper.fetch_pos_integer(opts, :timeout, @default_timeout),
         {:ok, startup_timeout} <-
           ProcessHelper.fetch_pos_integer(opts, :startup_timeout, @default_startup_timeout),
         {:ok, max_output_bytes} <-
           ProcessHelper.fetch_pos_integer(opts, :max_output_bytes, @default_max_output_bytes),
         {:ok, heap_max_mib} <-
           ProcessHelper.fetch_pos_integer(opts, :heap_max_mib, @default_heap_max_mib),
         {:ok, owner} <- ProcessHelper.validate_owner(Keyword.get(opts, :owner)),
         {:ok, mosa_bin} <- ProcessHelper.resolve_mosa_bin(opts),
         {:ok, work_dir, own_work_dir?} <-
           ProcessHelper.prepare_work_dir(opts, "mosa_ide_session") do
      owner_ref = if is_pid(owner), do: Process.monitor(owner), else: nil

      state = %__MODULE__{
        mosa_bin: mosa_bin,
        lang: lang,
        default_timeout: default_timeout,
        startup_timeout: startup_timeout,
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
    # バージョン確認と初期プロンプト待機で単一のデッドラインを共有する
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
  def handle_call({:query, _query, _timeout}, _from, %{current: current} = state)
      when not is_nil(current) do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:consult, _source_code, _timeout}, _from, %{current: current} = state)
      when not is_nil(current) do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:query, query, timeout_opt}, from, state) do
    dispatch_command(state, from, query, timeout_opt, :query)
  end

  def handle_call({:consult, _source_code, _timeout_opt}, _from, %{own_work_dir?: false} = state) do
    {:reply, {:error, :external_work_dir}, state}
  end

  def handle_call({:consult, source_code, timeout_opt}, from, state) do
    path = Path.join(state.work_dir, @consult_filename)

    case File.write(path, source_code) do
      :ok ->
        # トップレベル単体の consult/1 として実行し、再読み込み時の述語置換制約を避ける
        consult_cmd = "consult('#{@consult_filename}')."
        dispatch_command(state, from, consult_cmd, timeout_opt, :consult)

      {:error, reason} ->
        {:reply, {:error, {:write_failed, reason}}, state}
    end
  end

  def handle_call(:reset, _from, state) do
    if state.current do
      Process.cancel_timer(state.current.timer_ref)
      GenServer.reply(state.current.from, {:error, :reset})
    end

    if state.own_work_dir? do
      _ = File.rm(Path.join(state.work_dir, @consult_filename))
    end

    ProcessHelper.force_stop_port(state.port, state.os_pid)
    restart_mosa_reply(state, :ok)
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

  def handle_info({_port, {:data, _chunk}}, %{current: nil} = state) do
    {:noreply, state}
  end

  def handle_info({port, {:data, chunk}}, %{port: port, current: current} = state) do
    buffer = current.buffer <> chunk

    case match_sentinel_completion(buffer, current) do
      {:complete, body} ->
        Process.cancel_timer(current.timer_ref)

        if byte_size(body) > state.max_output_bytes do
          # プロンプト復帰（完了）済みのため mosa は再起動せずセッション状態を維持する
          GenServer.reply(current.from, {:error, :output_overflow})
        else
          GenServer.reply(current.from, format_command_reply(current.kind, body))
        end

        {:noreply, %{state | current: nil}}

      :incomplete ->
        max_buffer_bytes =
          state.max_output_bytes + byte_size(current.query) + byte_size(current.marker_cmd) + 128

        if byte_size(buffer) > max_buffer_bytes do
          handle_output_overflow(current, state)
        else
          {:noreply, %{state | current: %{current | buffer: buffer}}}
        end
    end
  end

  def handle_info({:query_timeout, seq}, %{current: %{seq: seq} = current} = state) do
    ProcessHelper.force_stop_port(state.port, state.os_pid)
    GenServer.reply(current.from, {:error, :timeout})
    restart_mosa_noreply(state)
  end

  def handle_info({:query_timeout, _stale_seq}, state) do
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, _status}}, %{port: active_port} = state)
      when port != active_port do
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    if state.current do
      Process.cancel_timer(state.current.timer_ref)
      GenServer.reply(state.current.from, {:error, {:process_exited, status}})
    end

    # すでに終了通知済みのため kill -9 は呼ばずポート参照のみ安全に閉じる
    ProcessHelper.safe_close_port(state.port)
    restart_mosa_noreply(state)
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
      Process.cancel_timer(state.current.timer_ref)
    end

    ProcessHelper.force_stop_port(state.port, state.os_pid)

    if state.own_work_dir? and is_binary(state.work_dir) do
      File.rm_rf(state.work_dir)
    end

    :ok
  end

  # セッション停止時や終了競合時に呼び出し元を巻き込まないための GenServer.call ラッパー
  defp safe_call(server, request, fallback) do
    ProcessHelper.safe_call(server, request, fallback, "MosaIde.Session")
  end

  # 未完了のまま出力上限を超過した暴走時は強制停止してエラー返信し、新プロセスで復旧する
  defp handle_output_overflow(current, state) do
    Process.cancel_timer(current.timer_ref)
    ProcessHelper.force_stop_port(state.port, state.os_pid)
    GenServer.reply(current.from, {:error, :output_overflow})
    restart_mosa_noreply(state)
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

  defp dispatch_command(state, from, command, timeout_opt, kind) do
    effective_timeout =
      if is_integer(timeout_opt) and timeout_opt > 0 do
        timeout_opt
      else
        state.default_timeout
      end

    next_seq = state.seq + 1
    marker = "__MOSA_IDE_SENTINEL_#{next_seq}__"

    # 内部コマンドのみ system: でトレース対象外にする。op/3 による : の変更に備えて関数記法を使う。
    marker_cmd =
      "':'(system, (write(user_output, '#{marker}'), nl(user_output), flush_output(user_output)))."

    # 複数解で選択点待ちになっても `\n` で打ち切ってからセンチネルを実行させる
    payload = "#{command}\n\n#{marker_cmd}\n"

    case ProcessHelper.send_port_command(state.port, payload) do
      :ok ->
        timer_ref = Process.send_after(self(), {:query_timeout, next_seq}, effective_timeout)

        current = %{
          seq: next_seq,
          from: from,
          query: command,
          kind: kind,
          marker: marker,
          marker_cmd: marker_cmd,
          buffer: "",
          timer_ref: timer_ref
        }

        {:noreply, %{state | seq: next_seq, current: current}}

      {:error, :not_running} ->
        # 直前のポート終了と競合した場合は呼び出し元を落とさずエラーを返し、即座に再起動する
        ProcessHelper.safe_close_port(state.port)
        restart_mosa_reply(state, {:error, :not_running})
    end
  end

  defp format_command_reply(:query, body), do: {:ok, body}
  defp format_command_reply(:consult, body), do: ProcessHelper.format_consult_reply(body)

  defp validate_query_timeout(nil), do: {:ok, nil}
  defp validate_query_timeout(t) when is_integer(t) and t > 0, do: {:ok, t}
  defp validate_query_timeout(_invalid), do: {:error, :invalid_timeout}

  defp open_mosa_port(%__MODULE__{startup_timeout: startup_timeout} = state) do
    deadline = System.monotonic_time(:millisecond) + startup_timeout
    ProcessHelper.open_mosa_port(state, deadline)
  end

  # センチネルの前後で同じプロンプトを要求し、クエリの出力に含まれる文字列と区別する。
  defp match_sentinel_completion(buffer, current) do
    case Enum.find(@repl_prompts, &ProcessHelper.binary_ends_with?(buffer, "\n" <> &1)) do
      nil -> :incomplete
      prompt -> match_sentinel_completion(buffer, current, prompt)
    end
  end

  defp match_sentinel_completion(buffer, current, prompt) do
    marker_tail = "#{current.marker_cmd}\n#{current.marker}\ntrue.\n#{prompt}"

    candidates = [
      {"\n#{prompt}\n" <> marker_tail, :normal},
      {"\n" <> prompt <> marker_tail, :choice},
      {prompt <> "\n" <> marker_tail, :normal},
      {prompt <> marker_tail, :choice}
    ]

    case Enum.find(candidates, fn {suffix, _kind} ->
           ProcessHelper.binary_ends_with?(buffer, suffix)
         end) do
      {suffix, kind} ->
        raw_len = byte_size(buffer) - byte_size(suffix)
        raw_body = binary_part(buffer, 0, raw_len)

        body =
          raw_body
          |> strip_query_echo(current.query)
          |> ProcessHelper.sanitize_utf8()
          |> maybe_normalize_choice_period(kind)

        {:complete, body}

      nil ->
        :incomplete
    end
  end

  defp strip_query_echo(raw_body, query) do
    echo = query <> "\n"

    if ProcessHelper.binary_starts_with?(raw_body, echo) do
      echo_len = byte_size(echo)
      binary_part(raw_body, echo_len, byte_size(raw_body) - echo_len)
    else
      raw_body
    end
  end

  defp maybe_normalize_choice_period(body, :choice), do: String.replace_suffix(body, "\n.", ".")
  defp maybe_normalize_choice_period(body, :normal), do: body
end
