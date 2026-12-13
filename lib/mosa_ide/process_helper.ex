defmodule MosaIde.ProcessHelper do
  @moduledoc """
  `MosaIde.Session`・`MosaIde.DebugSession`・`MosaIde.TestRunner`・`MosaIde.TraceParser`・
  `MosaIde.Builder`・`MosaIde.BuildArtifactStore` などの外部 Mosa ツール実行／解析／保管モジュール間で
  共通利用する Port 制御・入力検証・一時作業ディレクトリ生成・起動検証・ハッシュ算出ヘルパーです。

  本モジュールはアプリケーション内部利用専用であり、外部向けの公開 API ではありません。
  """

  require Logger

  alias MosaIde.MosaBin

  @supported_version_regex ~r/^mosa 0\.5\.\d+/
  @max_version_output_bytes 4_096
  @max_prompt_output_bytes 4_096
  @stderr_poll_interval_ms 50

  defguardp is_shutdown_reason(reason)
            when reason == :shutdown or
                   (is_tuple(reason) and tuple_size(reason) >= 1 and elem(reason, 0) == :shutdown)

  @sha256_chunk_bytes 65_536
  @initial_prompt "?- "

  @type watcher :: %{
          caller_pid: pid(),
          caller_ref: reference(),
          owner_pid: pid() | nil,
          owner_ref: reference() | nil
        }

  @doc """
  バージョン出力文字列が対応する Mosa バージョン（`mosa 0.5.x`）かを判定します。
  """
  @spec supported_version?(String.t()) :: boolean()
  def supported_version?(version) when is_binary(version) do
    Regex.match?(@supported_version_regex, version)
  end

  @doc """
  暗号学的乱数トークンを含む専用一時ディレクトリを排他作成し、パーミッションを `0o700` に設定します。
  """
  @spec create_temp_dir(String.t()) ::
          {:ok, String.t()} | {:error, {:work_dir_error, File.posix()}}
  def create_temp_dir(prefix) when is_binary(prefix) do
    token = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    dir = Path.join(System.tmp_dir!(), "#{prefix}_#{token}")

    case File.mkdir(dir) do
      :ok ->
        case File.chmod(dir, 0o700) do
          :ok ->
            {:ok, dir}

          {:error, reason} ->
            _ = File.rmdir(dir)
            {:error, {:work_dir_error, reason}}
        end

      {:error, reason} ->
        {:error, {:work_dir_error, reason}}
    end
  end

  @doc """
  Prolog ソースコードが有効な UTF-8 であり、ヌルバイトを含まないことを検証します。
  """
  @spec validate_source_code(binary()) :: :ok | {:error, :invalid_utf8 | :invalid_source}
  def validate_source_code(source_code) when is_binary(source_code) do
    cond do
      not String.valid?(source_code) -> {:error, :invalid_utf8}
      String.contains?(source_code, <<0>>) -> {:error, :invalid_source}
      true -> :ok
    end
  end

  @doc """
  `:owner` オプションが `nil` または PID であることを検証します。
  """
  @spec validate_owner(term()) :: {:ok, pid() | nil} | {:error, :invalid_options}
  def validate_owner(nil), do: {:ok, nil}
  def validate_owner(pid) when is_pid(pid), do: {:ok, pid}
  def validate_owner(_invalid), do: {:error, :invalid_options}

  @doc """
  `:lang` オプションがヌルバイトを含まない有効な UTF-8 文字列であることを検証します。
  """
  @spec validate_lang(term()) :: {:ok, String.t()} | {:error, :invalid_options}
  def validate_lang(lang) when is_binary(lang) do
    if String.valid?(lang) and not String.contains?(lang, <<0>>) do
      {:ok, lang}
    else
      {:error, :invalid_options}
    end
  end

  def validate_lang(_invalid), do: {:error, :invalid_options}

  @doc """
  パストラバーサル・オプション誤認・ログ行汚染を防ぐため、
  制御文字や先頭ハイフンを含まない `.pl` 拡張子の単純ファイル名のみ許可します。
  """
  @spec validate_pl_filename(term()) :: {:ok, String.t()} | {:error, :invalid_options}
  def validate_pl_filename(name) when is_binary(name) do
    if String.valid?(name) and
         name != "" and
         not String.starts_with?(name, "-") and
         not Regex.match?(~r/[\x00-\x1F\x7F]/, name) and
         not String.contains?(name, ["/", "\\"]) and
         Path.basename(name) == name and
         String.ends_with?(name, ".pl") and
         name not in [".pl", "..pl"] do
      {:ok, name}
    else
      {:error, :invalid_options}
    end
  end

  def validate_pl_filename(_invalid), do: {:error, :invalid_options}

  @doc """
  Prolog ソースコードを指定パスへ書き込み、失敗時は `{:error, {:write_failed, reason}}` へ正規化します。
  """
  @spec write_source_file(String.t(), binary()) :: :ok | {:error, {:write_failed, File.posix()}}
  def write_source_file(path, source_code) when is_binary(path) and is_binary(source_code) do
    case File.write(path, source_code) do
      :ok -> :ok
      {:error, reason} -> {:error, {:write_failed, reason}}
    end
  end

  @doc """
  指定ファイルをチャンク単位でストリーミング読み込みし、小文字 16 進の SHA-256 ダイジェストを返します。
  """
  @spec compute_file_sha256(String.t()) ::
          {:ok, String.t()} | {:error, {:read_artifact_failed, File.posix()}}
  def compute_file_sha256(path) when is_binary(path) do
    hash =
      path
      |> File.stream!(@sha256_chunk_bytes)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()

    {:ok, Base.encode16(hash, case: :lower)}
  rescue
    e in File.Error -> {:error, {:read_artifact_failed, e.reason}}
  end

  @doc """
  キーワードリストから正の整数オプションを取得・検証します。
  """
  @spec fetch_pos_integer(keyword(), atom(), pos_integer()) ::
          {:ok, pos_integer()} | {:error, :invalid_options}
  def fetch_pos_integer(opts, key, default) do
    case Keyword.get(opts, key, default) do
      val when is_integer(val) and val > 0 -> {:ok, val}
      _invalid -> {:error, :invalid_options}
    end
  end

  @doc """
  `Port.open/2` を安全に呼び出し、起動エラーを `{:error, {:spawn_failed, reason}}` へ正規化します。
  作業ディレクトリを変更する場合、親から継承する相対パスの `MOSA_LIB` は起動前に解決します。
  """
  @spec safe_open_port(String.t(), list()) :: {:ok, port()} | {:error, {:spawn_failed, term()}}
  def safe_open_port(executable, port_opts) when is_binary(executable) and is_list(port_opts) do
    {:ok, Port.open({:spawn_executable, executable}, resolve_mosa_lib(port_opts))}
  rescue
    e in ArgumentError -> {:error, {:spawn_failed, e.message}}
    e in ErlangError -> {:error, {:spawn_failed, e.original}}
  end

  defp resolve_mosa_lib(port_opts) do
    with true <- List.keymember?(port_opts, :cd, 0),
         value when is_binary(value) <- System.get_env("MOSA_LIB"),
         path = String.trim(value),
         :relative <- Path.type(path),
         {:env, env} when is_list(env) <- List.keyfind(port_opts, :env, 0, {:env, []}),
         false <- List.keymember?(env, ~c"MOSA_LIB", 0) or List.keymember?(env, "MOSA_LIB", 0),
         {:ok, resolved} <- MosaBin.resolve_real_path(path) do
      List.keystore(
        port_opts,
        :env,
        0,
        {:env, [{~c"MOSA_LIB", String.to_charlist(resolved)} | env]}
      )
    else
      _ -> port_opts
    end
  end

  @doc """
  稼働中ポートに紐づく OS プロセス ID を取得します。取得できない場合は `nil` を返します。
  """
  @spec fetch_os_pid(port()) :: non_neg_integer() | nil
  def fetch_os_pid(port) when is_port(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      _ -> nil
    end
  end

  @doc """
  BEAM 管理下で生存中のポートに限り `SIGKILL` を送出してからポートを安全に閉じます。
  """
  @spec force_stop_port(port() | nil, non_neg_integer() | nil) :: :ok
  def force_stop_port(port, os_pid) do
    if is_port(port) and Port.info(port) != nil do
      if is_integer(os_pid) do
        kill_pids([os_pid])
      end

      safe_close_port(port)
    end

    :ok
  end

  @doc """
  BEAM 管理下で生存中のポートに対し、`ps` で対象 `os_pid` 配下の子孫プロセスのみを抽出した上で
  単一 `kill -9` 呼び出しにより一括停止し、ポートを安全に閉じます。
  """
  @spec force_stop_port_tree(port() | nil, non_neg_integer() | nil) :: :ok
  def force_stop_port_tree(port, os_pid) do
    if is_port(port) and Port.info(port) != nil do
      if is_integer(os_pid) do
        kill_process_tree(os_pid)
      end

      safe_close_port(port)
    end

    :ok
  end

  @doc """
  ポートが開いている場合のみ例外を抑止して安全に閉じます。
  """
  @spec safe_close_port(port() | nil) :: :ok
  def safe_close_port(port) do
    if is_port(port) and Port.info(port) != nil do
      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc """
  不正な UTF-8 バイト列を置換文字（`U+FFFD`）へ置換し、有効な UTF-8 文字列へ正規化します。
  """
  @spec sanitize_utf8(binary()) :: String.t()
  def sanitize_utf8(binary) when is_binary(binary) do
    if String.valid?(binary) do
      binary
    else
      binary
      |> String.chunk(:valid)
      |> Enum.map_join(fn chunk ->
        if String.valid?(chunk), do: chunk, else: "\uFFFD"
      end)
    end
  end

  @doc """
  非 UTF-8 バイト列を置換文字（`U+FFFD`）へ正規化した上で、改行コードを `\\n` へ統一します。
  """
  @spec normalize_newlines(binary()) :: String.t()
  def normalize_newlines(binary) when is_binary(binary) do
    binary
    |> sanitize_utf8()
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
  end

  @doc """
  標準出力と標準エラー出力を結合して生出力文字列を生成します。
  """
  @spec combine_raw_output(String.t(), String.t()) :: String.t()
  def combine_raw_output("", ""), do: ""
  def combine_raw_output(stdout, ""), do: stdout
  def combine_raw_output("", stderr), do: stderr
  def combine_raw_output(stdout, stderr), do: stdout <> "\n" <> stderr

  @doc """
  文字列を改行で分割します。空文字列の場合は空リストを返します。
  """
  @spec split_lines(String.t()) :: [String.t()]
  def split_lines(""), do: []
  def split_lines(text) when is_binary(text), do: String.split(text, "\n")

  @doc """
  `filename`（および必要に応じ `file_path`）から `<prefix>(:<line>(:<col>))?: <msg>` 形式の
  診断行抽出用正規表現リストを生成します。
  """
  @spec build_diagnostic_regexes(String.t(), String.t() | nil) :: [Regex.t()]
  def build_diagnostic_regexes(filename, file_path) when is_binary(filename) do
    prefixes =
      if is_binary(file_path) and file_path != "" and file_path != filename do
        [filename, file_path]
      else
        [filename]
      end

    Enum.map(prefixes, fn prefix ->
      Regex.compile!("^" <> Regex.escape(prefix) <> "(?::(\\d+(?::\\d+(?:-\\d+)?)?))?:\\s*(.*)$")
    end)
  end

  @doc """
  診断行抽出用正規表現リストを用いて 1 行を照合し、`{:ok, detail}` または `:nomatch` を返します。
  """
  @spec match_diagnostic_line(String.t(), [Regex.t()]) :: {:ok, String.t()} | :nomatch
  def match_diagnostic_line(line, regexes) when is_binary(line) and is_list(regexes) do
    result =
      Enum.find_value(regexes, fn regex ->
        case Regex.run(regex, line) do
          [_full, "", message] ->
            trimmed_msg = String.trim(message)
            if trimmed_msg == "", do: nil, else: {:ok, trimmed_msg}

          [_full, location, message] ->
            trimmed_msg = String.trim(message)

            detail =
              if trimmed_msg == "", do: location, else: "#{location}: #{trimmed_msg}"

            {:ok, detail}

          nil ->
            nil
        end
      end)

    result || :nomatch
  end

  @doc """
  診断行に一致しなかった標準エラー行リストを表示用に整形します。
  """
  @spec format_unmatched_stderr([String.t()]) :: String.t()
  def format_unmatched_stderr(lines) when is_list(lines) do
    joined = Enum.join(lines, "\n")

    if String.trim(joined) == "" do
      ""
    else
      joined
      |> String.trim_leading("\n")
      |> String.trim_trailing("\n")
    end
  end

  @doc """
  呼び出し元や `:owner` の終了・中断、およびアプリケーション停止時に子プロセスと一時ディレクトリを
  確実に回収するため、`Task.Supervisor`（既定 `MosaIde.WorkerSupervisor`）配下の非リンク監視付き
  ワーカープロセス上で専用一時ディレクトリを用意して `fun.(work_dir, watcher)` を実行します。
  """
  @spec run_in_isolated_worker(keyword(), (String.t(), watcher() -> term())) :: term()
  def run_in_isolated_worker(opts, fun) when is_list(opts) and is_function(fun, 2) do
    owner = Keyword.get(opts, :owner)
    temp_prefix = Keyword.fetch!(opts, :temp_prefix)
    crash_tag = Keyword.fetch!(opts, :crash_tag)
    supervisor = Keyword.get(opts, :supervisor, MosaIde.WorkerSupervisor)

    caller_pid = self()
    run_ref = make_ref()

    case start_isolated_worker(
           supervisor,
           fn ->
             # Supervisor シャットダウン時も after の一時ディレクトリ削除やポート停止を完了させる
             Process.flag(:trap_exit, true)
             caller_ref = Process.monitor(caller_pid)

             receive do
               {^run_ref, :start} ->
                 execute_in_isolated_worker(
                   caller_pid,
                   caller_ref,
                   run_ref,
                   owner,
                   temp_prefix,
                   fun
                 )

               {:DOWN, ^caller_ref, :process, ^caller_pid, _reason} ->
                 :ok

               {:EXIT, _pid, reason} when is_shutdown_reason(reason) ->
                 Process.demonitor(caller_ref, [:flush])
                 :ok
             end
           end
         ) do
      {:ok, worker_pid} ->
        worker_ref = Process.monitor(worker_pid)
        send(worker_pid, {run_ref, :start})

        receive do
          {^run_ref, reply} ->
            Process.demonitor(worker_ref, [:flush])
            reply

          {:DOWN, ^worker_ref, :process, ^worker_pid, reason} ->
            {:error, {crash_tag, reason}}
        end

      {:error, reason} ->
        {:error, {crash_tag, reason}}
    end
  end

  @doc """
  隔離ワーカーが監視中の呼び出し元プロセスおよび `:owner` プロセスの生存、
  ならびに Supervisor からのシャットダウン通知を確認します。
  いずれかが終了済みまたはシャットダウン中の場合は `{:error, :cancelled}` を返します。
  """
  @spec check_watched_alive(watcher()) :: :ok | {:error, :cancelled}
  def check_watched_alive(%{
        caller_pid: caller_pid,
        caller_ref: caller_ref,
        owner_pid: owner_pid,
        owner_ref: owner_ref
      }) do
    receive do
      {:DOWN, ref, :process, _pid, _reason}
      when ref == caller_ref or (is_reference(owner_ref) and ref == owner_ref) ->
        {:error, :cancelled}

      {:EXIT, _pid, reason} when is_shutdown_reason(reason) ->
        {:error, :cancelled}
    after
      0 ->
        caller_ok? = Process.alive?(caller_pid)
        owner_ok? = is_nil(owner_pid) or Process.alive?(owner_pid)
        if caller_ok? and owner_ok?, do: :ok, else: {:error, :cancelled}
    end
  end

  @doc """
  一時作業ディレクトリ内で外部ツール（`mosatest` / `mosac` 等）の `--version` を検証し、
  対応バージョン（`mosa 0.5.x`）であることを確認します。
  """
  @spec verify_tool_version(String.t(), String.t(), pos_integer(), watcher(), keyword()) ::
          :ok | {:error, term()}
  def verify_tool_version(bin_path, work_dir, version_timeout, watcher, opts \\ [])
      when is_binary(bin_path) and is_binary(work_dir) and is_integer(version_timeout) and
             version_timeout > 0 and is_list(opts) do
    deadline = System.monotonic_time(:millisecond) + version_timeout
    kill_tree? = Keyword.get(opts, :kill_tree, false)

    port_opts = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      cd: String.to_charlist(work_dir),
      args: ["--version"]
    ]

    with {:ok, port} <- safe_open_port(bin_path, port_opts) do
      os_pid = fetch_os_pid(port)

      case collect_port_output(port, os_pid, deadline, @max_version_output_bytes, watcher,
             timeout_reason: :version_check_timeout,
             stderr_path: nil,
             kill_tree: kill_tree?
           ) do
        {:ok, 0, buffer} ->
          trimmed = buffer |> sanitize_utf8() |> String.trim()

          if supported_version?(trimmed) do
            :ok
          else
            {:error, {:unsupported_version, trimmed}}
          end

        {:ok, status, buffer} ->
          {:error, {:unsupported_version, {status, buffer |> sanitize_utf8() |> String.trim()}}}

        {:error, :output_overflow} ->
          {:error, {:unsupported_version, :output_too_large}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc """
  監視対象プロセス・出力サイズ上限（`stderr` 一時ファイル含む）・デッドラインを同時に監視しながら、
  ポートの標準出力と終了ステータスを収集します。
  """
  @spec collect_port_output(
          port(),
          non_neg_integer() | nil,
          integer(),
          pos_integer(),
          watcher(),
          keyword()
        ) :: {:ok, non_neg_integer(), binary()} | {:error, term()}
  def collect_port_output(port, os_pid, deadline, max_bytes, watcher, opts \\ [])
      when is_port(port) and is_integer(deadline) and is_integer(max_bytes) and max_bytes > 0 and
             is_list(opts) do
    timeout_reason = Keyword.get(opts, :timeout_reason, :timeout)
    stderr_path = Keyword.get(opts, :stderr_path)
    kill_tree? = Keyword.get(opts, :kill_tree, false)

    do_collect_port_output(
      port,
      os_pid,
      "",
      deadline,
      max_bytes,
      watcher.caller_ref,
      watcher.owner_ref,
      timeout_reason,
      stderr_path,
      kill_tree?
    )
  end

  @doc """
  指定ファイルを上限バイト数（`max_bytes`）以内で読み込みます。
  ファイルが存在しない場合は空文字列、上限超過時は `{:error, :output_overflow}` を返します。
  """
  @spec read_bounded_file(String.t(), integer()) ::
          {:ok, binary()} | {:error, :output_overflow | {:read_stderr_failed, File.posix()}}
  def read_bounded_file(_path, max_bytes) when max_bytes < 0, do: {:error, :output_overflow}

  def read_bounded_file(path, max_bytes) when is_binary(path) and is_integer(max_bytes) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, io} ->
        try do
          case :file.read(io, max_bytes + 1) do
            {:ok, content} when byte_size(content) > max_bytes ->
              {:error, :output_overflow}

            {:ok, content} ->
              {:ok, content}

            :eof ->
              {:ok, ""}

            {:error, reason} ->
              {:error, {:read_stderr_failed, reason}}
          end
        after
          :file.close(io)
        end

      {:error, :enoent} ->
        {:ok, ""}

      {:error, reason} ->
        {:error, {:read_stderr_failed, reason}}
    end
  end

  @doc """
  生バイナリの先頭が指定プレフィックスと一致するかを判定します（マルチバイト途中分割に対して安全）。
  """
  @spec binary_starts_with?(binary(), binary()) :: boolean()
  def binary_starts_with?(binary, prefix) when is_binary(binary) and is_binary(prefix) do
    bin_size = byte_size(binary)
    pre_size = byte_size(prefix)
    bin_size >= pre_size and binary_part(binary, 0, pre_size) == prefix
  end

  @doc """
  生バイナリの末尾が指定サフィックスと一致するかを判定します。
  """
  @spec binary_ends_with?(binary(), binary()) :: boolean()
  def binary_ends_with?(binary, suffix) when is_binary(binary) and is_binary(suffix) do
    bin_size = byte_size(binary)
    suf_size = byte_size(suffix)
    bin_size >= suf_size and binary_part(binary, bin_size - suf_size, suf_size) == suffix
  end

  @doc """
  `consult/1` の実行出力本文を解析し、`{:ok, output}` または `{:error, {:consult_failed, message}}` へ整形します。
  """
  @spec format_consult_reply(String.t()) ::
          {:ok, String.t()} | {:error, {:consult_failed, String.t()}}
  def format_consult_reply(body) when is_binary(body) do
    cond do
      body == "true." ->
        {:ok, ""}

      String.ends_with?(body, "\ntrue.") ->
        prefix_len = byte_size(body) - byte_size("\ntrue.")
        output = body |> binary_part(0, prefix_len) |> String.trim_trailing("\n")
        {:ok, output}

      String.ends_with?(body, "true.") ->
        prefix_len = byte_size(body) - byte_size("true.")
        {:ok, binary_part(body, 0, prefix_len)}

      body == "false." ->
        {:error, {:consult_failed, "コードの読み込みに失敗しました。"}}

      String.ends_with?(body, "\nfalse.") ->
        prefix_len = byte_size(body) - byte_size("\nfalse.")
        {:error, {:consult_failed, non_empty_consult_error(binary_part(body, 0, prefix_len))}}

      true ->
        {:error, {:consult_failed, non_empty_consult_error(body)}}
    end
  end

  @doc """
  稼働中のポートへ安全にコマンドを送信します。ポートが閉じている場合は `{:error, :not_running}` を返します。
  """
  @spec send_port_command(port() | nil, iodata()) :: :ok | {:error, :not_running}
  def send_port_command(port, payload) when is_port(port) do
    if Port.info(port) != nil do
      try do
        Port.command(port, payload)
        :ok
      rescue
        ArgumentError -> {:error, :not_running}
      end
    else
      {:error, :not_running}
    end
  end

  def send_port_command(_port, _payload), do: {:error, :not_running}

  @doc """
  オプション `:mosa_bin` または既定の解決経路（`MosaIde.MosaBin.resolve/0`）から `mosa` 実行ファイルを解決します。
  """
  @spec resolve_mosa_bin(keyword()) :: {:ok, String.t()} | {:error, term()}
  def resolve_mosa_bin(opts) when is_list(opts) do
    case Keyword.get(opts, :mosa_bin) do
      nil -> MosaBin.resolve()
      path when is_binary(path) -> MosaBin.resolve_path(path)
      _other -> {:error, :invalid_mosa_bin}
    end
  end

  @doc """
  セッション専用の作業ディレクトリを準備します。`:work_dir` 未指定時は一時ディレクトリを作成し、
  明示指定時は既存ディレクトリの存在のみ検証します（外部ディレクトリ保護フラグ `false`）。
  """
  @spec prepare_work_dir(keyword(), String.t()) ::
          {:ok, String.t(), boolean()} | {:error, term()}
  def prepare_work_dir(opts, prefix) when is_list(opts) and is_binary(prefix) do
    case Keyword.get(opts, :work_dir) do
      nil ->
        case create_temp_dir(prefix) do
          {:ok, dir} -> {:ok, dir, true}
          {:error, _reason} = error -> error
        end

      dir when is_binary(dir) and dir != "" ->
        expanded = Path.expand(dir)

        if File.dir?(expanded) do
          {:ok, expanded, false}
        else
          {:error, {:invalid_work_dir, expanded}}
        end

      _other ->
        {:error, :invalid_options}
    end
  end

  @doc """
  起動前に `mosa --version` を時間・出力サイズ制限付きで実行し、対応バージョン（`mosa 0.5.x`）を検証します。
  """
  @spec verify_mosa_version(String.t(), integer()) :: :ok | {:error, term()}
  def verify_mosa_version(mosa_bin, deadline)
      when is_binary(mosa_bin) and is_integer(deadline) do
    with {:ok, port} <-
           safe_open_port(mosa_bin, [
             :binary,
             :exit_status,
             :stderr_to_stdout,
             args: ["--version"]
           ]) do
      os_pid = fetch_os_pid(port)
      wait_version_output(port, os_pid, "", deadline)
    end
  end

  @doc """
  `MOSA_TRANSCRIPT=1`・`--heap-max`・作業ディレクトリ指定で `mosa` を起動し、初期プロンプト（`?- `）まで待機します。
  """
  @spec open_mosa_port(
          %{
            required(:mosa_bin) => String.t(),
            required(:lang) => String.t(),
            required(:heap_max_mib) => pos_integer(),
            required(:work_dir) => String.t()
          },
          integer()
        ) :: {:ok, port(), non_neg_integer() | nil} | {:error, term()}
  def open_mosa_port(
        %{
          mosa_bin: mosa_bin,
          lang: lang,
          heap_max_mib: heap_max_mib,
          work_dir: work_dir
        },
        deadline
      )
      when is_integer(deadline) do
    port_opts = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      cd: String.to_charlist(work_dir),
      args: ["--heap-max", Integer.to_string(heap_max_mib)],
      env: [
        {~c"MOSA_TRANSCRIPT", ~c"1"},
        {~c"LANG", String.to_charlist(lang)}
      ]
    ]

    with {:ok, port} <- safe_open_port(mosa_bin, port_opts) do
      os_pid = fetch_os_pid(port)

      case wait_initial_prompt(port, "", deadline) do
        :ok ->
          {:ok, port, os_pid}

        {:error, reason} = error when reason in [:startup_timeout, :startup_output_overflow] ->
          force_stop_port(port, os_pid)
          error

        {:error, _reason} = error ->
          safe_close_port(port)
          error
      end
    end
  end

  @doc """
  セッション停止時や終了競合時に呼び出し元を巻き込まないための `GenServer.call/3` ラッパーです。
  想定外の終了理由のみ警告ログへ記録します。
  """
  @spec safe_call(GenServer.server(), term(), term(), String.t()) :: term()
  def safe_call(server, request, fallback, module_label) when is_binary(module_label) do
    try do
      GenServer.call(server, request, :infinity)
    catch
      :exit, reason ->
        maybe_log_unexpected_exit(module_label, request, reason)
        fallback
    end
  end

  defp start_isolated_worker(supervisor, fun) do
    Task.Supervisor.start_child(supervisor, fun, restart: :temporary)
  catch
    :exit, reason -> {:error, reason}
  end

  defp execute_in_isolated_worker(caller_pid, caller_ref, run_ref, owner, temp_prefix, fun) do
    {owner_pid, owner_ref} =
      if is_pid(owner) and owner != caller_pid do
        {owner, Process.monitor(owner)}
      else
        {nil, nil}
      end

    watcher = %{
      caller_pid: caller_pid,
      caller_ref: caller_ref,
      owner_pid: owner_pid,
      owner_ref: owner_ref
    }

    reply =
      with :ok <- check_watched_alive(watcher),
           {:ok, work_dir} <- create_temp_dir(temp_prefix) do
        try do
          fun.(work_dir, watcher)
        after
          remove_worker_dir(work_dir)
        end
      end

    Process.demonitor(caller_ref, [:flush])
    if is_reference(owner_ref), do: Process.demonitor(owner_ref, [:flush])
    send(caller_pid, {run_ref, reply})
  end

  # ビルド中断時、終了直前のコンパイラが削除中のディレクトリにファイルを残すことがある。
  defp remove_worker_dir(work_dir) do
    with {:error, _, _} <- File.rm_rf(work_dir) do
      Process.sleep(50)

      case File.rm_rf(work_dir) do
        {:ok, _} -> :ok
        {:error, reason, _} -> Logger.warning("隔離ワーカーの一時ディレクトリ削除に失敗しました: #{inspect(reason)}")
      end
    end
  end

  defp do_collect_port_output(
         port,
         os_pid,
         buffer,
         deadline,
         max_bytes,
         caller_ref,
         owner_ref,
         timeout_reason,
         stderr_path,
         kill_tree?
       ) do
    # 大量の出力チャンクが滞留していても呼び出し元や :owner の停止・Supervisor 終了を優先検知して即座に中断する
    receive do
      {:DOWN, ref, :process, _pid, _reason}
      when ref == caller_ref or (is_reference(owner_ref) and ref == owner_ref) ->
        stop_port_by_strategy(port, os_pid, kill_tree?)
        {:error, :cancelled}

      {:EXIT, _pid, reason} when is_shutdown_reason(reason) ->
        stop_port_by_strategy(port, os_pid, kill_tree?)
        {:error, :cancelled}
    after
      0 ->
        # receive の after 0 は受信済みメッセージを優先する。出力が途切れない場合も
        # 期限が来たら次のチャンクを処理せず停止する。
        remaining = deadline - System.monotonic_time(:millisecond)

        cond do
          remaining <= 0 ->
            stop_port_by_strategy(port, os_pid, kill_tree?)
            {:error, timeout_reason}

          stderr_exceeded?(stderr_path, byte_size(buffer), max_bytes) ->
            stop_port_by_strategy(port, os_pid, kill_tree?)
            {:error, :output_overflow}

          true ->
            wait_ms =
              if is_binary(stderr_path) do
                min(remaining, @stderr_poll_interval_ms)
              else
                remaining
              end

            receive do
              {:DOWN, ref, :process, _pid, _reason}
              when ref == caller_ref or (is_reference(owner_ref) and ref == owner_ref) ->
                stop_port_by_strategy(port, os_pid, kill_tree?)
                {:error, :cancelled}

              {:EXIT, _pid, reason} when is_shutdown_reason(reason) ->
                stop_port_by_strategy(port, os_pid, kill_tree?)
                {:error, :cancelled}

              {^port, {:data, chunk}} ->
                new_buffer = buffer <> chunk

                if byte_size(new_buffer) > max_bytes do
                  stop_port_by_strategy(port, os_pid, kill_tree?)
                  {:error, :output_overflow}
                else
                  do_collect_port_output(
                    port,
                    os_pid,
                    new_buffer,
                    deadline,
                    max_bytes,
                    caller_ref,
                    owner_ref,
                    timeout_reason,
                    stderr_path,
                    kill_tree?
                  )
                end

              {^port, {:exit_status, status}} ->
                safe_close_port(port)

                if System.monotonic_time(:millisecond) >= deadline,
                  do: {:error, timeout_reason},
                  else: {:ok, status, buffer}
            after
              wait_ms ->
                do_collect_port_output(
                  port,
                  os_pid,
                  buffer,
                  deadline,
                  max_bytes,
                  caller_ref,
                  owner_ref,
                  timeout_reason,
                  stderr_path,
                  kill_tree?
                )
            end
        end
    end
  end

  defp stop_port_by_strategy(port, os_pid, true), do: force_stop_port_tree(port, os_pid)
  defp stop_port_by_strategy(port, os_pid, false), do: force_stop_port(port, os_pid)

  defp stderr_exceeded?(nil, _stdout_bytes, _max_bytes), do: false

  defp stderr_exceeded?(stderr_path, stdout_bytes, max_bytes) when is_binary(stderr_path) do
    case File.stat(stderr_path) do
      {:ok, %File.Stat{size: size}} -> stdout_bytes + size > max_bytes
      {:error, _reason} -> false
    end
  end

  # 対象 os_pid 配下の子孫 PID を親→子（pre-order）順で抽出し、単一 kill -9 呼び出しで一括停止する
  # （親を先に停止することで、子停止中に新たな子プロセスが fork される余地を絶つ）
  defp kill_process_tree(os_pid) do
    case collect_descendant_pids(os_pid) do
      {:ok, descendant_pids} ->
        kill_pids([os_pid | descendant_pids])

      :error ->
        kill_pids([os_pid])
    end
  end

  defp collect_descendant_pids(root_pid) do
    case System.find_executable("ps") do
      nil ->
        :error

      ps_bin ->
        case System.cmd(ps_bin, ["-e", "-o", "pid=,ppid="], stderr_to_stdout: true) do
          {output, 0} ->
            children_map = build_children_map(output)

            {descendants, _visited} =
              collect_preorder(root_pid, children_map, MapSet.new([root_pid]))

            {:ok, descendants}

          _other ->
            :error
        end
    end
  end

  defp build_children_map(ps_output) do
    ps_output
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line) do
        [pid_str, ppid_str] ->
          with {pid, ""} <- Integer.parse(pid_str),
               {ppid, ""} <- Integer.parse(ppid_str) do
            Map.update(acc, ppid, [pid], &[pid | &1])
          else
            _ -> acc
          end

        _other ->
          acc
      end
    end)
  end

  defp collect_preorder(parent_pid, children_map, visited) do
    children = Map.get(children_map, parent_pid, [])

    Enum.reduce(children, {[], visited}, fn child_pid, {acc_pids, acc_visited} ->
      if MapSet.member?(acc_visited, child_pid) do
        {acc_pids, acc_visited}
      else
        next_visited = MapSet.put(acc_visited, child_pid)

        {child_descendants, final_visited} =
          collect_preorder(child_pid, children_map, next_visited)

        {acc_pids ++ [child_pid | child_descendants], final_visited}
      end
    end)
  end

  defp kill_pids([_ | _] = pids) do
    case System.find_executable("kill") do
      nil ->
        :ok

      kill_bin ->
        pid_args = pids |> Enum.uniq() |> Enum.map(&Integer.to_string/1)
        System.cmd(kill_bin, ["-9" | pid_args], stderr_to_stdout: true)
        :ok
    end
  end

  defp non_empty_consult_error(text) do
    case String.trim(text) do
      "" -> "コードの読み込みに失敗しました。"
      message -> message
    end
  end

  defp wait_version_output(port, os_pid, buffer, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        new_buffer = buffer <> chunk

        if byte_size(new_buffer) > @max_version_output_bytes do
          force_stop_port(port, os_pid)
          {:error, {:unsupported_version, :output_too_large}}
        else
          wait_version_output(port, os_pid, new_buffer, deadline)
        end

      {^port, {:exit_status, 0}} ->
        safe_close_port(port)
        trimmed = buffer |> sanitize_utf8() |> String.trim()

        if supported_version?(trimmed) do
          :ok
        else
          {:error, {:unsupported_version, trimmed}}
        end

      {^port, {:exit_status, status}} ->
        safe_close_port(port)
        {:error, {:unsupported_version, {status, buffer |> sanitize_utf8() |> String.trim()}}}
    after
      remaining ->
        force_stop_port(port, os_pid)
        {:error, :version_check_timeout}
    end
  end

  defp wait_initial_prompt(port, buffer, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        new_buffer = buffer <> chunk

        cond do
          binary_ends_with?(new_buffer, @initial_prompt) ->
            :ok

          byte_size(new_buffer) > @max_prompt_output_bytes ->
            {:error, :startup_output_overflow}

          true ->
            wait_initial_prompt(port, new_buffer, deadline)
        end

      {^port, {:exit_status, status}} ->
        {:error, {:startup_exited, status}}
    after
      remaining ->
        {:error, :startup_timeout}
    end
  end

  defp maybe_log_unexpected_exit(module_label, request, {inner_reason, {GenServer, :call, _args}}) do
    if not expected_stop_reason?(inner_reason) do
      Logger.warning(
        "#{module_label} call #{inspect(request_tag(request))} exited unexpectedly: #{inspect(inner_reason)}"
      )
    end
  end

  defp maybe_log_unexpected_exit(module_label, request, reason) do
    if not expected_stop_reason?(reason) do
      Logger.warning(
        "#{module_label} call #{inspect(request_tag(request))} exited unexpectedly: #{inspect(reason)}"
      )
    end
  end

  defp request_tag(request) when is_tuple(request) and tuple_size(request) > 0,
    do: elem(request, 0)

  defp request_tag(request), do: request

  defp expected_stop_reason?(reason)
       when reason in [
              :noproc,
              :normal,
              :shutdown,
              :startup_timeout,
              :version_check_timeout,
              :startup_output_overflow
            ],
       do: true

  defp expected_stop_reason?({:shutdown, _}), do: true

  defp expected_stop_reason?({tag, _})
       when tag in [:unsupported_version, :startup_exited, :spawn_failed, :restart_failed],
       do: true

  defp expected_stop_reason?(_other), do: false
end
