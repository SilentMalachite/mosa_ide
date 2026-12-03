defmodule MosaIde.Session do
  @moduledoc """
  Elixir の `Port` と `GenServer` を用いてローカルの `mosa` プロセスを常駐制御するモジュールです。

  非 TTY パイプ経由でも対話 REPL モードを維持するため `MOSA_TRANSCRIPT=1` を付与して起動し、
  クエリごとに一意なセンチネルマーカーを送信して出力境界を厳密に判定します。
  タイムアウト、出力上限超過、異常終了時には不要な孤児プロセスを残さないよう制御したうえで再起動します。

  ## 標準入力待機述語の制限
  クエリ本体とセンチネルコマンドを同一の標準入力パイプへ連続送信する非対話実行方式のため、
  `read/1` や `get_char/1` 等の標準入力待機述語による対話入力には対応していません。
  これらの述語が入力待ちで待機し続ける場合は、クエリタイムアウトにより強制停止および自動再起動で復帰します。
  """

  use GenServer

  alias MosaIde.MosaBin

  @default_timeout 5_000
  @default_startup_timeout 3_000
  @default_max_output_bytes 1_048_576
  @default_lang "ja_JP.UTF-8"
  @initial_prompt "?- "

  @type query_state :: %{
          seq: pos_integer(),
          from: GenServer.from(),
          query: String.t(),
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
    :port,
    :os_pid,
    seq: 0,
    current: nil
  ]

  @type t :: %__MODULE__{
          mosa_bin: String.t(),
          lang: String.t(),
          default_timeout: pos_integer(),
          startup_timeout: pos_integer(),
          max_output_bytes: pos_integer(),
          port: port() | nil,
          os_pid: non_neg_integer() | nil,
          seq: non_neg_integer(),
          current: query_state() | nil
        }

  @doc """
  `MosaIde.Session` プロセスを起動します。

  ## オプション
  - `:name` - GenServer に登録する名前
  - `:mosa_bin` - `mosa` 実行ファイルまたはディレクトリパス（省略時は `MosaIde.MosaBin.resolve/0`）
  - `:lang` - サブプロセスへ渡す `LANG` 環境変数（既定 `"ja_JP.UTF-8"`）
  - `:timeout` - クエリの既定タイムアウト（正の整数ミリ秒、既定 `5_000`）
  - `:startup_timeout` - 起動時の初期プロンプト待機タイムアウト（正の整数ミリ秒、既定 `3_000`）
  - `:max_output_bytes` - 1 クエリあたりの最大出力バイト数（正の整数、既定 `1_048_576`）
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
  常駐中の `mosa` プロセスに対して Prolog クエリを実行し、出力結果を返します。

  クォート外の `%` 行末コメントおよび `/* ... */` ブロックコメントを取り除き、
  末尾にピリオド `.` が無い場合は自動で補完します。
  コメントや空白のみのクエリは `{:error, :empty_query}` を返します。

  ## オプション
  - `:timeout` - このクエリに対するタイムアウト（正の整数ミリ秒、または省略/`nil`）
  """
  @spec query(GenServer.server(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def query(server, query_string, opts \\ []) when is_binary(query_string) and is_list(opts) do
    with {:ok, timeout} <- validate_query_timeout(Keyword.get(opts, :timeout)),
         {:ok, normalized} <- normalize_query(query_string) do
      GenServer.call(server, {:query, normalized, timeout}, :infinity)
    end
  end

  @doc """
  実行中の `mosa` プロセスを強制終了して再起動し、インタプリタ状態を初期化します。

  クエリ実行中に呼び出した場合、待機中の呼び出し元には `{:error, :reset}` が返ります。
  """
  @spec reset(GenServer.server()) :: :ok | {:error, term()}
  def reset(server) do
    GenServer.call(server, :reset, 10_000)
  end

  @doc """
  現在稼働中の `mosa` プロセスの OS PID を返します。
  """
  @spec os_pid(GenServer.server()) :: non_neg_integer() | nil
  def os_pid(server) do
    GenServer.call(server, :os_pid)
  end

  @doc """
  セッションを正常終了します。
  """
  @spec stop(GenServer.server()) :: :ok
  def stop(server) do
    GenServer.stop(server, :normal)
  end

  @impl true
  def init(opts) do
    # Supervisor / ExUnit 終了時に確実に terminate/2 を呼んで孤児プロセスを防ぐ
    Process.flag(:trap_exit, true)

    with {:ok, lang} <- validate_lang(Keyword.get(opts, :lang, @default_lang)),
         {:ok, default_timeout} <- fetch_pos_integer(opts, :timeout, @default_timeout),
         {:ok, startup_timeout} <-
           fetch_pos_integer(opts, :startup_timeout, @default_startup_timeout),
         {:ok, max_output_bytes} <-
           fetch_pos_integer(opts, :max_output_bytes, @default_max_output_bytes),
         {:ok, mosa_bin} <- resolve_mosa_bin(opts),
         {:ok, port, os_pid} <- open_mosa_port(mosa_bin, lang, startup_timeout) do
      {:ok,
       %__MODULE__{
         mosa_bin: mosa_bin,
         lang: lang,
         default_timeout: default_timeout,
         startup_timeout: startup_timeout,
         max_output_bytes: max_output_bytes,
         port: port,
         os_pid: os_pid
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:query, _query, _timeout}, _from, %{current: current} = state)
      when not is_nil(current) do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:query, query, timeout_opt}, from, state) do
    effective_timeout =
      if is_integer(timeout_opt) and timeout_opt > 0 do
        timeout_opt
      else
        state.default_timeout
      end

    next_seq = state.seq + 1
    marker = "__MOSA_IDE_SENTINEL_#{next_seq}__"
    marker_cmd = "write(user_output, '#{marker}'), nl(user_output), flush_output(user_output)."

    # 複数解で選択点待ちになっても `\n` で打ち切ってからセンチネルを実行させる
    payload = "#{query}\n\n#{marker_cmd}\n"

    Port.command(state.port, payload)
    timer_ref = Process.send_after(self(), {:query_timeout, next_seq}, effective_timeout)

    current = %{
      seq: next_seq,
      from: from,
      query: query,
      marker: marker,
      marker_cmd: marker_cmd,
      buffer: "",
      timer_ref: timer_ref
    }

    {:noreply, %{state | seq: next_seq, current: current}}
  end

  def handle_call(:reset, _from, state) do
    if state.current do
      Process.cancel_timer(state.current.timer_ref)
      GenServer.reply(state.current.from, {:error, :reset})
    end

    force_stop_port(state.port, state.os_pid)

    case open_mosa_port(state.mosa_bin, state.lang, state.startup_timeout) do
      {:ok, new_port, new_os_pid} ->
        {:reply, :ok, %{state | port: new_port, os_pid: new_os_pid, current: nil}}

      {:error, reason} ->
        {:stop, {:restart_failed, reason}, {:error, reason},
         %{state | port: nil, os_pid: nil, current: nil}}
    end
  end

  def handle_call(:os_pid, _from, state) do
    {:reply, state.os_pid, state}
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
        if byte_size(body) > state.max_output_bytes do
          handle_output_overflow(current, state)
        else
          Process.cancel_timer(current.timer_ref)
          GenServer.reply(current.from, {:ok, body})
          {:noreply, %{state | current: nil}}
        end

      :incomplete ->
        max_buffer_bytes =
          state.max_output_bytes + byte_size(current.query) + byte_size(current.marker_cmd) + 64

        if byte_size(buffer) > max_buffer_bytes do
          handle_output_overflow(current, state)
        else
          {:noreply, %{state | current: %{current | buffer: buffer}}}
        end
    end
  end

  def handle_info({:query_timeout, seq}, %{current: %{seq: seq} = current} = state) do
    force_stop_port(state.port, state.os_pid)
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
    safe_close_port(state.port)
    restart_mosa_noreply(state)
  end

  def handle_info(_other, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.current do
      Process.cancel_timer(state.current.timer_ref)
    end

    force_stop_port(state.port, state.os_pid)
    :ok
  end

  # 出力上限超過時は実行中プロセスを強制停止してエラー返信し、新プロセスで復旧する
  defp handle_output_overflow(current, state) do
    Process.cancel_timer(current.timer_ref)
    force_stop_port(state.port, state.os_pid)
    GenServer.reply(current.from, {:error, :output_overflow})
    restart_mosa_noreply(state)
  end

  defp restart_mosa_noreply(state) do
    case open_mosa_port(state.mosa_bin, state.lang, state.startup_timeout) do
      {:ok, new_port, new_os_pid} ->
        {:noreply, %{state | port: new_port, os_pid: new_os_pid, current: nil}}

      {:error, reason} ->
        {:stop, {:restart_failed, reason}, %{state | port: nil, os_pid: nil, current: nil}}
    end
  end

  defp validate_query_timeout(nil), do: {:ok, nil}
  defp validate_query_timeout(t) when is_integer(t) and t > 0, do: {:ok, t}
  defp validate_query_timeout(_invalid), do: {:error, :invalid_timeout}

  defp validate_lang(lang) when is_binary(lang), do: {:ok, lang}
  defp validate_lang(_invalid), do: {:error, :invalid_options}

  defp fetch_pos_integer(opts, key, default) do
    case Keyword.get(opts, key, default) do
      val when is_integer(val) and val > 0 -> {:ok, val}
      _invalid -> {:error, :invalid_options}
    end
  end

  # クエリ文字列の改行正規化、コメント除去、空白行除外、末尾ピリオド補完を行う
  # MOSA_TRANSCRIPT=1 は空行やコメント単独行でもプロンプトを再出力するため送信前に除去する
  defp normalize_query(query_string) do
    cleaned =
      query_string
      |> String.replace("\r\n", "\n")
      |> strip_prolog_comments()
      |> String.split("\n")
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.join("\n")
      |> String.trim()

    cond do
      cleaned == "" ->
        {:error, :empty_query}

      String.ends_with?(cleaned, ".") ->
        {:ok, cleaned}

      true ->
        {:ok, cleaned <> "."}
    end
  end

  defp strip_prolog_comments(binary) do
    binary
    |> scan_prolog(:normal, [])
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp scan_prolog("", _state, acc), do: acc

  # クォート外・コメント外
  defp scan_prolog("/*" <> rest, :normal, acc) do
    scan_prolog(rest, :block_comment, [" " | acc])
  end

  defp scan_prolog("%" <> rest, :normal, acc) do
    scan_prolog(rest, :line_comment, acc)
  end

  defp scan_prolog(<<"0'\\", c::utf8, rest::binary>>, :normal, acc) do
    scan_prolog(rest, :normal, [<<"0'\\", c::utf8>> | acc])
  end

  defp scan_prolog(<<"0'", c::utf8, rest::binary>>, :normal, acc) do
    scan_prolog(rest, :normal, [<<"0'", c::utf8>> | acc])
  end

  defp scan_prolog("0'" <> rest, :normal, acc) do
    scan_prolog(rest, :normal, ["0'" | acc])
  end

  defp scan_prolog("'" <> rest, :normal, acc) do
    scan_prolog(rest, :single_quote, ["'" | acc])
  end

  defp scan_prolog("\"" <> rest, :normal, acc) do
    scan_prolog(rest, :double_quote, ["\"" | acc])
  end

  defp scan_prolog(<<c::utf8, rest::binary>>, :normal, acc) do
    scan_prolog(rest, :normal, [<<c::utf8>> | acc])
  end

  defp scan_prolog(<<byte, rest::binary>>, :normal, acc) do
    scan_prolog(rest, :normal, [<<byte>> | acc])
  end

  # シングルクォート内（\\, \', '' エスケープを保持）
  defp scan_prolog("\\\\" <> rest, :single_quote, acc) do
    scan_prolog(rest, :single_quote, ["\\\\" | acc])
  end

  defp scan_prolog("\\'" <> rest, :single_quote, acc) do
    scan_prolog(rest, :single_quote, ["\\'" | acc])
  end

  defp scan_prolog("''" <> rest, :single_quote, acc) do
    scan_prolog(rest, :single_quote, ["''" | acc])
  end

  defp scan_prolog("'" <> rest, :single_quote, acc) do
    scan_prolog(rest, :normal, ["'" | acc])
  end

  defp scan_prolog(<<c::utf8, rest::binary>>, :single_quote, acc) do
    scan_prolog(rest, :single_quote, [<<c::utf8>> | acc])
  end

  defp scan_prolog(<<byte, rest::binary>>, :single_quote, acc) do
    scan_prolog(rest, :single_quote, [<<byte>> | acc])
  end

  # ダブルクォート内（\\, \", "" エスケープを保持）
  defp scan_prolog("\\\\" <> rest, :double_quote, acc) do
    scan_prolog(rest, :double_quote, ["\\\\" | acc])
  end

  defp scan_prolog("\\\"" <> rest, :double_quote, acc) do
    scan_prolog(rest, :double_quote, ["\\\"" | acc])
  end

  defp scan_prolog("\"\"" <> rest, :double_quote, acc) do
    scan_prolog(rest, :double_quote, ["\"\"" | acc])
  end

  defp scan_prolog("\"" <> rest, :double_quote, acc) do
    scan_prolog(rest, :normal, ["\"" | acc])
  end

  defp scan_prolog(<<c::utf8, rest::binary>>, :double_quote, acc) do
    scan_prolog(rest, :double_quote, [<<c::utf8>> | acc])
  end

  defp scan_prolog(<<byte, rest::binary>>, :double_quote, acc) do
    scan_prolog(rest, :double_quote, [<<byte>> | acc])
  end

  # ブロックコメント内（開始時に " " を出力済みのため */ まで読み飛ばす）
  defp scan_prolog("*/" <> rest, :block_comment, acc) do
    scan_prolog(rest, :normal, acc)
  end

  defp scan_prolog(<<_c::utf8, rest::binary>>, :block_comment, acc) do
    scan_prolog(rest, :block_comment, acc)
  end

  defp scan_prolog(<<_byte, rest::binary>>, :block_comment, acc) do
    scan_prolog(rest, :block_comment, acc)
  end

  # 行末コメント内（改行は残して行境界を保つ）
  defp scan_prolog("\n" <> rest, :line_comment, acc) do
    scan_prolog(rest, :normal, ["\n" | acc])
  end

  defp scan_prolog(<<_c::utf8, rest::binary>>, :line_comment, acc) do
    scan_prolog(rest, :line_comment, acc)
  end

  defp scan_prolog(<<_byte, rest::binary>>, :line_comment, acc) do
    scan_prolog(rest, :line_comment, acc)
  end

  defp resolve_mosa_bin(opts) do
    case Keyword.get(opts, :mosa_bin) do
      nil -> MosaBin.resolve()
      path when is_binary(path) -> MosaBin.resolve_path(path)
      _other -> {:error, :invalid_mosa_bin}
    end
  end

  # MOSA_TRANSCRIPT=1 で mosa を起動し、最初の "?- " プロンプトまで待機する
  defp open_mosa_port(mosa_bin, lang, startup_timeout) do
    port =
      Port.open({:spawn_executable, mosa_bin}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [],
        env: [
          {~c"MOSA_TRANSCRIPT", ~c"1"},
          {~c"LANG", String.to_charlist(lang)}
        ]
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    deadline = System.monotonic_time(:millisecond) + startup_timeout

    case wait_initial_prompt(port, "", deadline) do
      :ok ->
        {:ok, port, os_pid}

      {:error, :startup_timeout} = error ->
        force_stop_port(port, os_pid)
        error

      {:error, _reason} = error ->
        safe_close_port(port)
        error
    end
  end

  defp wait_initial_prompt(port, buffer, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        new_buffer = buffer <> chunk

        if binary_ends_with?(new_buffer, @initial_prompt) do
          :ok
        else
          wait_initial_prompt(port, new_buffer, deadline)
        end

      {^port, {:exit_status, status}} ->
        {:error, {:startup_exited, status}}
    after
      remaining ->
        {:error, :startup_timeout}
    end
  end

  # センチネル出力とそれに続く "true.\n?- " までの完全なサフィックスを照合する
  defp match_sentinel_completion(buffer, current) do
    marker_tail = "#{current.marker_cmd}\n#{current.marker}\ntrue.\n?- "

    candidates = [
      {"\n?- \n" <> marker_tail, :normal},
      {"\n?- " <> marker_tail, :choice},
      {"?- \n" <> marker_tail, :normal},
      {"?- " <> marker_tail, :choice}
    ]

    case Enum.find(candidates, fn {suffix, _kind} -> binary_ends_with?(buffer, suffix) end) do
      {suffix, kind} ->
        raw_len = byte_size(buffer) - byte_size(suffix)
        raw_body = binary_part(buffer, 0, raw_len)

        body =
          raw_body
          |> String.replace_prefix("#{current.query}\n", "")
          |> maybe_normalize_choice_period(kind)

        {:complete, body}

      nil ->
        :incomplete
    end
  end

  defp maybe_normalize_choice_period(body, :choice), do: String.replace_suffix(body, "\n.", ".")
  defp maybe_normalize_choice_period(body, :normal), do: body

  defp binary_ends_with?(binary, suffix) do
    bin_size = byte_size(binary)
    suf_size = byte_size(suffix)
    bin_size >= suf_size and binary_part(binary, bin_size - suf_size, suf_size) == suffix
  end

  # BEAM 管理下で生存中のポートに限り SIGKILL してからポートを閉じ、PID 再利用リスクを防ぐ
  defp force_stop_port(port, os_pid) do
    if is_port(port) and Port.info(port) != nil do
      if is_integer(os_pid) do
        case System.find_executable("kill") do
          nil ->
            :ok

          kill_bin ->
            System.cmd(kill_bin, ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
            :ok
        end
      end

      safe_close_port(port)
    end

    :ok
  end

  defp safe_close_port(port) do
    if is_port(port) and Port.info(port) != nil do
      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end
end
