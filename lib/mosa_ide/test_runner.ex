defmodule MosaIde.TestRunner do
  @moduledoc """
  ローカルの `mosatest` バイナリを非同期・タイムアウト付きで安全に実行し、
  Prolog テスト結果と出力を構造化して返すモジュールです。

  ## 安全性・ライフサイクル管理
  - 実行ごとに暗号学的乱数トークンを含む専用の一時作業ディレクトリ（`0o700`）を作成し、
    終了・タイムアウト・キャンセル・例外のいずれの経路でも必ず `File.rm_rf/1` で削除します。
  - POSIX シェルの位置引数経由で標準出力（`Port`）と標準エラー出力（一時ファイル）を完全に分離し、
    改行なし `write/1` やユーザー出力による診断パースの誤判定を防止します。
  - 実行中も標準出力の受信サイズに加えて標準エラー出力一時ファイルのサイズを定期監視し、
    ファイルサイズ上限（`ulimit -f`）との多重防御でディスク・出力洪水発生時に即座に `SIGKILL` します。
  - なお、テスト失敗時（終了コード非 0）にユーザーコード自身が `user_error` へ `<filename>: ...`
    形式の行を出力した場合、`mosatest` の診断行と出力形式上区別できないため失敗項目として集計されます。
  - `mosatest` 実行ファイルには作業ディレクトリからの相対ファイル名（既定 `"main.pl"`）のみを
    引数として渡し、出力への作業ディレクトリ絶対パスの露出を防ぎます。
  - 呼び出し元（LiveView の `start_async` / `cancel_async`）および任意の `:owner` プロセスから
    分離された監視付きワーカー上でポートを管理するため、呼び出し元や `:owner` が終了（`:normal`
    終了を含む）した場合も即座に `mosatest` プロセスへ `SIGKILL` を送出して孤児プロセスを防止します。
  - なお、`mosatest` は `--heap-max` 引数および `MOSA_HEAP_MAX` 環境変数の対象外であるため、
    実行時間上限（`:timeout`）・出力サイズ上限（`:max_output_bytes`）・終了時 `SIGKILL` により保護します。
  - 出力形式の互換性を保証するため、実行前に `mosatest --version` で対応バージョン
    （`mosa 0.5.x`）であることを検証します。
  """

  alias MosaIde.{MosaBin, ProcessHelper}

  @default_timeout 10_000
  @default_version_timeout 3_000
  @default_max_output_bytes 1_048_576
  @max_version_output_bytes 4_096
  @stderr_poll_interval_ms 50
  @default_lang "ja_JP.UTF-8"
  @default_filename "main.pl"
  @no_tests_regex ~r/^mosatest:\s+(?:.+ に試験がありません|no tests in .+)$/

  @type status :: :passed | :failed | :no_tests | :error

  @type failure_entry :: %{
          index: pos_integer(),
          file: String.t(),
          detail: String.t()
        }

  @type result :: %{
          status: status(),
          exit_status: non_neg_integer(),
          duration_ms: non_neg_integer(),
          failures: [failure_entry()],
          failure_count: non_neg_integer(),
          stdout: String.t(),
          stderr: String.t(),
          unmatched_stderr: String.t(),
          raw_output: String.t(),
          summary: String.t()
        }

  @doc """
  指定された Prolog ソースコードを一時ファイルへ書き出し、`mosatest` を実行して結果を返します。

  ## オプション
  - `:mosatest_bin` - `mosatest` 実行ファイルまたはディレクトリパス（省略時は `MosaIde.MosaBin.resolve_mosatest/0`）
  - `:owner` - セッションや画面などの所有プロセス PID（指定時は呼び出し元タスクとあわせて終了を監視し即座に中断）
  - `:timeout` - テスト実行のタイムアウト（正の整数ミリ秒、既定 `10_000`）
  - `:version_timeout` - バージョン確認のタイムアウト（正の整数ミリ秒、既定 `3_000`）
  - `:max_output_bytes` - テスト出力（標準出力と標準エラー出力の合計）の最大許容バイト数（正の整数、既定 `1_048_576`）。なお、ディスク肥大防止の `ulimit -f` により、テストプロセスが `open/3` 等で書き込むファイルサイズ上限も連動して制限されます
  - `:lang` - サブプロセスへ渡す `LANG` 環境変数（既定 `"ja_JP.UTF-8"`）
  - `:filename` - 一時作業ディレクトリ内に作成するテストファイル名（`.pl` 拡張子の単純ファイル名のみ、既定 `"main.pl"`）
  """
  @spec run(String.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def run(source_code, opts \\ []) when is_binary(source_code) and is_list(opts) do
    with :ok <- ProcessHelper.validate_source_code(source_code),
         {:ok, config} <- validate_options(opts) do
      run_in_isolated_worker(source_code, config)
    end
  end

  @doc """
  `mosatest` の終了コードと標準出力・標準エラー出力を解析し、構造化された結果マップを返します。

  ## オプション
  - `:filename` - 表示・失敗抽出の基準となるファイル名（既定 `"main.pl"`）
  - `:file_path` - 一時ファイルのフルパス（絶対パスプレフィックス出力へのフォールバック照合用）
  - `:duration_ms` - 実行所要時間（非負整数ミリ秒、既定 `0`）
  """
  @spec parse_output(non_neg_integer(), binary(), binary(), keyword()) :: result()
  def parse_output(exit_status, stdout, stderr, opts \\ [])
      when is_integer(exit_status) and exit_status >= 0 and is_binary(stdout) and
             is_binary(stderr) and is_list(opts) do
    filename = Keyword.get(opts, :filename, @default_filename)
    file_path = Keyword.get(opts, :file_path)
    duration_ms = Keyword.get(opts, :duration_ms, 0)

    norm_stdout = normalize_text(stdout)
    norm_stderr = normalize_text(stderr)

    trimmed_stdout = String.trim_trailing(norm_stdout, "\n")
    trimmed_stderr = String.trim_trailing(norm_stderr, "\n")
    raw_output = combine_raw_output(trimmed_stdout, trimmed_stderr)

    if exit_status == 0 do
      %{
        status: :passed,
        exit_status: 0,
        duration_ms: duration_ms,
        failures: [],
        failure_count: 0,
        stdout: trimmed_stdout,
        stderr: trimmed_stderr,
        unmatched_stderr: format_unmatched_stderr(split_lines(trimmed_stderr)),
        raw_output: raw_output,
        summary: "すべてのテストが合格しました。"
      }
    else
      parse_non_zero_output(
        exit_status,
        trimmed_stdout,
        trimmed_stderr,
        raw_output,
        filename,
        file_path,
        duration_ms
      )
    end
  end

  defp parse_non_zero_output(
         exit_status,
         trimmed_stdout,
         trimmed_stderr,
         raw_output,
         filename,
         file_path,
         duration_ms
       ) do
    stderr_lines = split_lines(trimmed_stderr)
    diagnostic_regexes = build_diagnostic_regexes(filename, file_path)

    {failure_details, unmatched_lines} =
      partition_diagnostic_lines(stderr_lines, diagnostic_regexes)

    cond do
      failure_details != [] ->
        failures =
          failure_details
          |> Enum.with_index(1)
          |> Enum.map(fn {detail, index} ->
            %{index: index, file: filename, detail: detail}
          end)

        failure_count = length(failures)

        %{
          status: :failed,
          exit_status: exit_status,
          duration_ms: duration_ms,
          failures: failures,
          failure_count: failure_count,
          stdout: trimmed_stdout,
          stderr: trimmed_stderr,
          unmatched_stderr: format_unmatched_stderr(unmatched_lines),
          raw_output: raw_output,
          summary: "#{failure_count} 件のテスト失敗またはエラーがあります。"
        }

      Enum.any?(stderr_lines, &Regex.match?(@no_tests_regex, &1)) ->
        other_lines = Enum.reject(stderr_lines, &Regex.match?(@no_tests_regex, &1))

        %{
          status: :no_tests,
          exit_status: exit_status,
          duration_ms: duration_ms,
          failures: [],
          failure_count: 0,
          stdout: trimmed_stdout,
          stderr: trimmed_stderr,
          unmatched_stderr: format_unmatched_stderr(other_lines),
          raw_output: raw_output,
          summary: "実行対象のテスト（test/3）が見つかりませんでした。"
        }

      true ->
        %{
          status: :error,
          exit_status: exit_status,
          duration_ms: duration_ms,
          failures: [],
          failure_count: 0,
          stdout: trimmed_stdout,
          stderr: trimmed_stderr,
          unmatched_stderr: format_unmatched_stderr(stderr_lines),
          raw_output: raw_output,
          summary: format_error_exit_summary(exit_status)
        }
    end
  end

  defp format_error_exit_summary(153) do
    "mosatest の実行がファイルサイズ上限超過（SIGXFSZ / 終了コード: 153）で終了しました。テスト内のファイル出力サイズを確認してください。"
  end

  defp format_error_exit_summary(exit_status) do
    "mosatest の実行がエラーで終了しました（終了コード: #{exit_status}）。"
  end

  # 非 UTF-8 バイト列を置換文字（U+FFFD）へ置換して、JSON エンコード時のクラッシュを防ぐ
  defp normalize_text(binary) do
    binary
    |> sanitize_utf8()
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
  end

  defp sanitize_utf8(binary) when is_binary(binary) do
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

  defp combine_raw_output("", ""), do: ""
  defp combine_raw_output(stdout, ""), do: stdout
  defp combine_raw_output("", stderr), do: stderr
  defp combine_raw_output(stdout, stderr), do: stdout <> "\n" <> stderr

  defp split_lines(""), do: []
  defp split_lines(text), do: String.split(text, "\n")

  defp build_diagnostic_regexes(filename, file_path) do
    prefixes =
      if is_binary(file_path) and file_path != "" and file_path != filename do
        [filename, file_path]
      else
        [filename]
      end

    Enum.map(prefixes, fn prefix ->
      Regex.compile!("^" <> Regex.escape(prefix) <> "(?::(\\d+(?::\\d+)?))?:\\s*(.*)$")
    end)
  end

  defp partition_diagnostic_lines(stderr_lines, regexes) do
    {details_rev, unmatched_rev} =
      Enum.reduce(stderr_lines, {[], []}, fn line, {details, unmatched} ->
        case match_diagnostic_line(line, regexes) do
          {:ok, detail} -> {[detail | details], unmatched}
          :nomatch -> {details, [line | unmatched]}
        end
      end)

    {Enum.reverse(details_rev), Enum.reverse(unmatched_rev)}
  end

  defp format_unmatched_stderr(lines) do
    joined = Enum.join(lines, "\n")

    if String.trim(joined) == "" do
      ""
    else
      joined
      |> String.trim_leading("\n")
      |> String.trim_trailing("\n")
    end
  end

  defp match_diagnostic_line(line, regexes) do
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

  # 呼び出し元や :owner が終了・中断された際も子プロセスと一時ディレクトリを確実に片付けるため、
  # 非リンクの監視付きワーカープロセス上で実行する
  defp run_in_isolated_worker(source_code, config) do
    caller_pid = self()
    run_ref = make_ref()

    {worker_pid, worker_ref} =
      spawn_monitor(fn ->
        execute_in_worker(caller_pid, run_ref, source_code, config)
      end)

    receive do
      {^run_ref, reply} ->
        Process.demonitor(worker_ref, [:flush])
        reply

      {:DOWN, ^worker_ref, :process, ^worker_pid, reason} ->
        {:error, {:runner_crashed, reason}}
    end
  end

  defp execute_in_worker(caller_pid, run_ref, source_code, config) do
    caller_ref = Process.monitor(caller_pid)

    {owner_pid, owner_ref} =
      if is_pid(config.owner) and config.owner != caller_pid do
        {config.owner, Process.monitor(config.owner)}
      else
        {nil, nil}
      end

    reply =
      with :ok <- check_watched_alive(caller_pid, caller_ref, owner_pid, owner_ref),
           {:ok, work_dir} <- ProcessHelper.create_temp_dir("mosa_ide_test") do
        try do
          run_in_work_dir(
            work_dir,
            source_code,
            config,
            caller_pid,
            caller_ref,
            owner_pid,
            owner_ref
          )
        after
          File.rm_rf(work_dir)
        end
      end

    Process.demonitor(caller_ref, [:flush])
    if is_reference(owner_ref), do: Process.demonitor(owner_ref, [:flush])
    send(caller_pid, {run_ref, reply})
  end

  defp run_in_work_dir(
         work_dir,
         source_code,
         config,
         caller_pid,
         caller_ref,
         owner_pid,
         owner_ref
       ) do
    test_file_path = Path.join(work_dir, config.filename)

    with :ok <- check_watched_alive(caller_pid, caller_ref, owner_pid, owner_ref),
         :ok <- write_source_file(test_file_path, source_code),
         :ok <- check_watched_alive(caller_pid, caller_ref, owner_pid, owner_ref),
         :ok <- verify_mosatest_version(work_dir, config, caller_ref, owner_ref),
         :ok <- check_watched_alive(caller_pid, caller_ref, owner_pid, owner_ref) do
      run_mosatest_process(work_dir, test_file_path, config, caller_ref, owner_ref)
    end
  end

  defp write_source_file(path, source_code) do
    case File.write(path, source_code) do
      :ok -> :ok
      {:error, reason} -> {:error, {:write_failed, reason}}
    end
  end

  defp check_watched_alive(caller_pid, caller_ref, owner_pid, owner_ref) do
    receive do
      {:DOWN, ref, :process, _pid, _reason}
      when ref == caller_ref or (is_reference(owner_ref) and ref == owner_ref) ->
        {:error, :cancelled}
    after
      0 ->
        caller_ok? = Process.alive?(caller_pid)
        owner_ok? = is_nil(owner_pid) or Process.alive?(owner_pid)
        if caller_ok? and owner_ok?, do: :ok, else: {:error, :cancelled}
    end
  end

  # 実行前に mosatest --version を確認し、対応バージョン（mosa 0.5.x）であることを保証する
  defp verify_mosatest_version(work_dir, config, caller_ref, owner_ref) do
    deadline = System.monotonic_time(:millisecond) + config.version_timeout

    port_opts = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      cd: String.to_charlist(work_dir),
      args: ["--version"]
    ]

    with {:ok, port} <- ProcessHelper.safe_open_port(config.mosatest_bin, port_opts) do
      os_pid = ProcessHelper.fetch_os_pid(port)

      case collect_port_output(
             port,
             os_pid,
             "",
             deadline,
             @max_version_output_bytes,
             caller_ref,
             owner_ref,
             :version_check_timeout,
             nil
           ) do
        {:ok, 0, buffer} ->
          trimmed = buffer |> sanitize_utf8() |> String.trim()

          if ProcessHelper.supported_version?(trimmed) do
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

  # POSIX シェル経由で stdout と stderr を完全分離して mosatest を実行する（exec により OS PID を引き継ぐ）
  defp run_mosatest_process(work_dir, test_file_path, config, caller_ref, owner_ref) do
    case System.find_executable("sh") do
      nil ->
        {:error, {:spawn_failed, :sh_not_found}}

      sh_bin ->
        stderr_token = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
        stderr_path = Path.join(work_dir, ".mosatest_stderr_#{stderr_token}")

        started_at = System.monotonic_time(:millisecond)
        deadline = started_at + config.timeout
        stderr_ulimit_blocks = stderr_ulimit_blocks(config.max_output_bytes)

        port_opts = [
          :binary,
          :exit_status,
          cd: String.to_charlist(work_dir),
          args: [
            "-c",
            ~s(ulimit -f "$4" 2>/dev/null || :; exec "$1" "$2" 2>"$3"),
            "--",
            config.mosatest_bin,
            config.filename,
            stderr_path,
            Integer.to_string(stderr_ulimit_blocks)
          ],
          env: [{~c"LANG", String.to_charlist(config.lang)}]
        ]

        with {:ok, port} <- ProcessHelper.safe_open_port(sh_bin, port_opts) do
          os_pid = ProcessHelper.fetch_os_pid(port)

          case collect_port_output(
                 port,
                 os_pid,
                 "",
                 deadline,
                 config.max_output_bytes,
                 caller_ref,
                 owner_ref,
                 :timeout,
                 stderr_path
               ) do
            {:ok, exit_status, stdout_buffer} ->
              remaining_bytes = config.max_output_bytes - byte_size(stdout_buffer)

              with {:ok, stderr_buffer} <- read_bounded_file(stderr_path, remaining_bytes) do
                duration_ms = max(System.monotonic_time(:millisecond) - started_at, 0)

                {:ok,
                 parse_output(exit_status, stdout_buffer, stderr_buffer,
                   filename: config.filename,
                   file_path: test_file_path,
                   duration_ms: duration_ms
                 )}
              end

            {:error, _reason} = error ->
              error
          end
        end
    end
  end

  defp read_bounded_file(_path, max_bytes) when max_bytes < 0, do: {:error, :output_overflow}

  defp read_bounded_file(path, max_bytes) do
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

  # 512 バイトブロック単位のファイルサイズ上限（max_output_bytes + 8 KiB 以上、最小 16 KiB）
  # 通常の書き込みが max_output_bytes を超えた直後に OS 側でもディスク肥大を止める多重防御として機能する
  defp stderr_ulimit_blocks(max_output_bytes) do
    max(div(max_output_bytes, 512) + 16, 32)
  end

  defp collect_port_output(
         port,
         os_pid,
         buffer,
         deadline,
         max_bytes,
         caller_ref,
         owner_ref,
         timeout_reason,
         stderr_path
       ) do
    # 大量の出力チャンクが滞留していても呼び出し元や :owner の停止を優先検知して即座に中断する
    receive do
      {:DOWN, ref, :process, _pid, _reason}
      when ref == caller_ref or (is_reference(owner_ref) and ref == owner_ref) ->
        ProcessHelper.force_stop_port(port, os_pid)
        {:error, :cancelled}
    after
      0 ->
        if stderr_exceeded?(stderr_path, byte_size(buffer), max_bytes) do
          ProcessHelper.force_stop_port(port, os_pid)
          {:error, :output_overflow}
        else
          remaining = max(deadline - System.monotonic_time(:millisecond), 0)

          wait_ms =
            if is_binary(stderr_path) do
              min(remaining, @stderr_poll_interval_ms)
            else
              remaining
            end

          receive do
            {:DOWN, ref, :process, _pid, _reason}
            when ref == caller_ref or (is_reference(owner_ref) and ref == owner_ref) ->
              ProcessHelper.force_stop_port(port, os_pid)
              {:error, :cancelled}

            {^port, {:data, chunk}} ->
              new_buffer = buffer <> chunk

              if byte_size(new_buffer) > max_bytes do
                ProcessHelper.force_stop_port(port, os_pid)
                {:error, :output_overflow}
              else
                collect_port_output(
                  port,
                  os_pid,
                  new_buffer,
                  deadline,
                  max_bytes,
                  caller_ref,
                  owner_ref,
                  timeout_reason,
                  stderr_path
                )
              end

            {^port, {:exit_status, status}} ->
              ProcessHelper.safe_close_port(port)
              {:ok, status, buffer}
          after
            wait_ms ->
              cond do
                stderr_exceeded?(stderr_path, byte_size(buffer), max_bytes) ->
                  ProcessHelper.force_stop_port(port, os_pid)
                  {:error, :output_overflow}

                System.monotonic_time(:millisecond) >= deadline ->
                  ProcessHelper.force_stop_port(port, os_pid)
                  {:error, timeout_reason}

                true ->
                  collect_port_output(
                    port,
                    os_pid,
                    buffer,
                    deadline,
                    max_bytes,
                    caller_ref,
                    owner_ref,
                    timeout_reason,
                    stderr_path
                  )
              end
          end
        end
    end
  end

  defp stderr_exceeded?(nil, _stdout_bytes, _max_bytes), do: false

  defp stderr_exceeded?(stderr_path, stdout_bytes, max_bytes) when is_binary(stderr_path) do
    case File.stat(stderr_path) do
      {:ok, %File.Stat{size: size}} -> stdout_bytes + size > max_bytes
      {:error, _reason} -> false
    end
  end

  defp validate_options(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, timeout} <- ProcessHelper.fetch_pos_integer(opts, :timeout, @default_timeout),
           {:ok, version_timeout} <-
             ProcessHelper.fetch_pos_integer(opts, :version_timeout, @default_version_timeout),
           {:ok, max_output_bytes} <-
             ProcessHelper.fetch_pos_integer(opts, :max_output_bytes, @default_max_output_bytes),
           {:ok, owner} <- ProcessHelper.validate_owner(Keyword.get(opts, :owner)),
           {:ok, lang} <- ProcessHelper.validate_lang(Keyword.get(opts, :lang, @default_lang)),
           {:ok, filename} <- validate_filename(Keyword.get(opts, :filename, @default_filename)),
           {:ok, mosatest_bin} <- resolve_mosatest_bin(opts) do
        {:ok,
         %{
           timeout: timeout,
           version_timeout: version_timeout,
           max_output_bytes: max_output_bytes,
           owner: owner,
           lang: lang,
           filename: filename,
           mosatest_bin: mosatest_bin
         }}
      end
    else
      {:error, :invalid_options}
    end
  end

  # パストラバーサル・オプション誤認・ログ行汚染を防ぐため、
  # 制御文字や先頭ハイフンを含まない .pl 拡張子の単純ファイル名のみ許可する
  defp validate_filename(name) when is_binary(name) do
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

  defp validate_filename(_invalid), do: {:error, :invalid_options}

  defp resolve_mosatest_bin(opts) do
    case Keyword.get(opts, :mosatest_bin) do
      nil -> MosaBin.resolve_mosatest()
      path when is_binary(path) -> MosaBin.resolve_tool_path(:mosatest, path)
      _other -> {:error, :invalid_mosatest_bin}
    end
  end
end
