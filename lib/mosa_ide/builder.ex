defmodule MosaIde.Builder do
  @moduledoc """
  ローカルの `mosac` バイナリを非同期・タイムアウト付きで安全に実行し、
  Prolog プログラムをネイティブ実行ファイルへコンパイルするモジュールです。

  ## 安全性・ライフサイクル管理
  - 実行ごとに暗号学的乱数トークンを含む専用の一時作業ディレクトリ（`0o700`）を作成し、
    `TMPDIR` / `TMP` / `TEMP` も同ディレクトリへ向けてコンパイラ一時ファイルを隔離した上で、
    ビルド完了・失敗・タイムアウト・キャンセル・例外のいずれの経路でも `.mosac-cache` を含め
    必ず `File.rm_rf/1` で削除します。
  - POSIX シェル経由で標準出力（`Port`）と標準エラー出力（一時ファイル）を完全に分離し、
    ログ出力サイズ上限（`:max_output_bytes`）を超過した場合は即座に強制終了します。
  - `mosac build` は内部で C++ コンパイラ・CMake・リンカなどの子プロセスを起動するため、
    タイムアウト・出力超過・キャンセル時は `ps` により対象 `os_pid` 配下の子孫プロセスのみを
    抽出して単一 `kill -9` 呼び出しで一括停止し、BEAM や無関係なプロセスを巻き込まずに停止します。
  - 生成された実行ファイルには `ulimit -f` によるログ連動制限を適用せず、成果物サイズ上限
    （`:max_artifact_bytes`）を分離して検証します。
  - 出力ファイル名（`:output_name`）は NFC 正規化・文字数／バイト長制限・日本語を含む
    ホワイトリスト文字種検証を行い、パストラバーサルや特殊文字・制御文字による偽装を防ぎます。
  - 出力形式の互換性を保証するため、実行前に `mosac --version` で対応バージョン
    （`mosa 0.5.x`）であることを検証します。
  """

  alias MosaIde.{MosaBin, ProcessHelper}

  @default_timeout 60_000
  @default_version_timeout 3_000
  @default_max_output_bytes 1_048_576
  @default_max_artifact_bytes 67_108_864
  @default_lang "ja_JP.UTF-8"
  @default_filename "main.pl"
  @default_output_name "main"
  @max_output_name_graphemes 64
  @max_output_name_bytes 192

  # 先頭は英数字・実在かな文字・漢字のみ、2文字目以降はそれらに加え ._- を許可する（結合用濁点・半濁点や未割当符号位置を除外）
  @output_name_regex ~r/\A[A-Za-z0-9\x{3041}-\x{3096}\x{309D}-\x{309F}\x{30A1}-\x{30FA}\x{30FC}-\x{30FF}\x{4E00}-\x{9FFF}\x{3400}-\x{4DBF}\x{3005}][A-Za-z0-9\x{3041}-\x{3096}\x{309D}-\x{309F}\x{30A1}-\x{30FA}\x{30FC}-\x{30FF}\x{4E00}-\x{9FFF}\x{3400}-\x{4DBF}\x{3005}._-]*\z/u
  @mosac_diagnostic_regex ~r/^mosac:\s*(.+)$/

  # mosac --verbose などの進捗・情報メッセージ（エラー診断ではなく未抽出 stderr へ残す対象）
  # ※ mosa-prolog v0.5.2 の日英メッセージカタログから抽出。将来の mosac アップデートで文言が変わった場合は見直すこと。
  @mosac_info_prefixes [
    # 日本語ロケール
    "実行:",
    "結ぶ翻訳済みライブラリ:",
    "原文だけを同梱するライブラリ",
    "キャッシュを使います:",
    "一時ディレクトリを残しました:",
    "実行時ライブラリを同梱の源から作ります:",
    "源から作った実行時ライブラリを使い回します:",
    # 英語ロケール
    "running:",
    "linked translated libraries:",
    "libraries bundled as source only",
    "using the cache:",
    "kept the temporary directory:",
    "building the runtime library from the bundled source:",
    "reusing the runtime library built from source:"
  ]

  @type status :: :succeeded | :failed

  @type diagnostic_entry :: %{
          index: pos_integer(),
          file: String.t(),
          detail: String.t()
        }

  @type artifact_metadata :: %{
          output_name: String.t(),
          size: pos_integer(),
          sha256: String.t(),
          interactive?: boolean(),
          debug?: boolean(),
          verbose?: boolean()
        }

  @type result :: %{
          status: status(),
          exit_status: non_neg_integer(),
          duration_ms: non_neg_integer(),
          output_name: String.t(),
          artifact_size: non_neg_integer() | nil,
          artifact_sha256: String.t() | nil,
          artifact_result: term(),
          diagnostics: [diagnostic_entry()],
          diagnostic_count: non_neg_integer(),
          stdout: String.t(),
          stderr: String.t(),
          unmatched_stderr: String.t(),
          raw_output: String.t(),
          summary: String.t()
        }

  @doc """
  出力ファイル名（日本語を含む）を検証し、NFC 正規化済みの文字列を返します。

  ## 検証ルール
  - 前後の空白（半角／全角スペース含む）を除去した上で NFC 正規化を行います。
  - 文字数は 1〜64 文字、かつ UTF-8 バイト長は 192 バイト以内である必要があります。
  - 先頭は英数字・ひらがな・カタカナ・漢字のみ、2 文字目以降は `.` / `_` / `-` も許可します。
  - `..` の含有、末尾が `.` で終わる名前、パス区切り文字（`/` / `\\`）、空白文字、制御文字、双方向制御文字、
    `.pl` 拡張子（大文字・小文字を区別しない）、および入力ソースファイル名（`filename`）との衝突は拒否されます。
  """
  @spec validate_output_name(term(), String.t()) ::
          {:ok, String.t()} | {:error, :invalid_output_name}
  def validate_output_name(name, filename \\ @default_filename)

  def validate_output_name(name, filename) when is_binary(name) and is_binary(filename) do
    if String.valid?(name) do
      trimmed = String.trim(name)

      case :unicode.characters_to_nfc_binary(trimmed) do
        normalized when is_binary(normalized) ->
          downcased = String.downcase(normalized, :ascii)

          if normalized != "" and
               String.length(normalized) <= @max_output_name_graphemes and
               byte_size(normalized) <= @max_output_name_bytes and
               not String.contains?(normalized, "..") and
               not String.ends_with?(normalized, ".") and
               not String.ends_with?(downcased, ".pl") and
               downcased != String.downcase(filename, :ascii) and
               Regex.match?(@output_name_regex, normalized) do
            {:ok, normalized}
          else
            {:error, :invalid_output_name}
          end

        _other ->
          {:error, :invalid_output_name}
      end
    else
      {:error, :invalid_output_name}
    end
  end

  def validate_output_name(_invalid, _filename), do: {:error, :invalid_output_name}

  @doc """
  指定された Prolog ソースコードを一時ファイルへ書き出し、`mosac build` を実行して結果を返します。

  ## オプション
  - `:mosac_bin` - `mosac` 実行ファイルまたはディレクトリパス（省略時は `MosaIde.MosaBin.resolve_mosac/0`）
  - `:output_name` - 出力実行ファイル名（既定 `"main"`。日本語許可・ホワイトリスト検証あり）
  - `:interactive` - `--interactive` フラグを付与するか（真偽値、既定 `false`）
  - `:debug` - `--debug` フラグを付与するか（真偽値、既定 `false`）
  - `:verbose` - `--verbose` フラグを付与するか（真偽値、既定 `false`）
  - `:owner` - セッションや画面などの所有プロセス PID（指定時は呼び出し元とあわせて監視し即座に中断）
  - `:timeout` - ビルド実行のタイムアウト（正の整数ミリ秒、既定 `60_000`）
  - `:version_timeout` - バージョン確認のタイムアウト（正の整数ミリ秒、既定 `3_000`）
  - `:max_output_bytes` - ログ出力（`stdout` と `stderr` の合計）の最大許容バイト数（正の整数、既定 `1_048_576`）
  - `:max_artifact_bytes` - 生成実行ファイルの最大許容バイト数（正の整数、既定 `67_108_864`）
  - `:lang` - サブプロセスへ渡す `LANG` 環境変数（既定 `"ja_JP.UTF-8"`）
  - `:filename` - 一時作業ディレクトリ内の入力ファイル名（`.pl` 拡張子の単純ファイル名のみ、既定 `"main.pl"`）
  - `:on_artifact` - ビルド成功・成果物検証後に作業ディレクトリ削除前で呼び出す `fn artifact_path, metadata -> ... end`
  - `:on_artifact_cancel` - `:on_artifact` 実行直後にキャンセル（呼び出し元または `:owner` 終了）を検知した場合にロールバック処理を行う `fn artifact_result -> ... end`
  """
  @spec build(String.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def build(source_code, opts \\ []) when is_binary(source_code) and is_list(opts) do
    with :ok <- ProcessHelper.validate_source_code(source_code),
         {:ok, config} <- validate_options(opts) do
      ProcessHelper.run_in_isolated_worker(
        [owner: config.owner, temp_prefix: "mosa_ide_build", crash_tag: :builder_crashed],
        fn work_dir, watcher ->
          run_in_work_dir(work_dir, source_code, config, watcher)
        end
      )
    end
  end

  @doc """
  `mosac build` の終了コードと標準出力・標準エラー出力を解析し、構造化された結果マップを返します。

  ## オプション
  - `:filename` - 診断行抽出の基準となる入力ファイル名（既定 `"main.pl"`）
  - `:file_path` - 一時入力ファイルのフルパス（絶対パスプレフィックス出力へのフォールバック照合用）
  - `:output_name` - 出力実行ファイル名（既定 `"main"`）
  - `:duration_ms` - 実行所要時間（非負整数ミリ秒、既定 `0`）
  - `:artifact_size` - 成功時の成果物サイズ（バイト数、既定 `nil`）
  - `:artifact_sha256` - 成功時の成果物 SHA-256（小文字 16 進文字列、既定 `nil`）
  - `:artifact_result` - 成功時の `:on_artifact` コールバック戻り値（既定 `nil`）
  """
  @spec parse_output(non_neg_integer(), binary(), binary(), keyword()) :: result()
  def parse_output(exit_status, stdout, stderr, opts \\ [])
      when is_integer(exit_status) and exit_status >= 0 and is_binary(stdout) and
             is_binary(stderr) and is_list(opts) do
    filename = Keyword.get(opts, :filename, @default_filename)
    file_path = Keyword.get(opts, :file_path)
    output_name = Keyword.get(opts, :output_name, @default_output_name)
    duration_ms = Keyword.get(opts, :duration_ms, 0)

    norm_stdout = ProcessHelper.normalize_newlines(stdout)
    norm_stderr = ProcessHelper.normalize_newlines(stderr)

    trimmed_stdout = String.trim_trailing(norm_stdout, "\n")
    trimmed_stderr = String.trim_trailing(norm_stderr, "\n")
    raw_output = ProcessHelper.combine_raw_output(trimmed_stdout, trimmed_stderr)

    if exit_status == 0 do
      %{
        status: :succeeded,
        exit_status: 0,
        duration_ms: duration_ms,
        output_name: output_name,
        artifact_size: Keyword.get(opts, :artifact_size),
        artifact_sha256: Keyword.get(opts, :artifact_sha256),
        artifact_result: Keyword.get(opts, :artifact_result),
        diagnostics: [],
        diagnostic_count: 0,
        stdout: trimmed_stdout,
        stderr: trimmed_stderr,
        unmatched_stderr:
          ProcessHelper.format_unmatched_stderr(ProcessHelper.split_lines(trimmed_stderr)),
        raw_output: raw_output,
        summary: "ビルドが完了しました（#{output_name}）。"
      }
    else
      parse_failed_output(
        exit_status,
        trimmed_stdout,
        trimmed_stderr,
        raw_output,
        filename,
        file_path,
        output_name,
        duration_ms
      )
    end
  end

  defp parse_failed_output(
         exit_status,
         trimmed_stdout,
         trimmed_stderr,
         raw_output,
         filename,
         file_path,
         output_name,
         duration_ms
       ) do
    stderr_lines = ProcessHelper.split_lines(trimmed_stderr)
    diagnostic_regexes = ProcessHelper.build_diagnostic_regexes(filename, file_path)

    {raw_diagnostics, unmatched_lines} =
      partition_diagnostic_lines(stderr_lines, diagnostic_regexes, filename)

    diagnostics =
      raw_diagnostics
      |> Enum.with_index(1)
      |> Enum.map(fn {{file, detail}, index} ->
        %{index: index, file: file, detail: detail}
      end)

    diagnostic_count = length(diagnostics)

    summary =
      if diagnostic_count > 0 do
        "#{diagnostic_count} 件のビルドエラーまたは診断メッセージがあります。"
      else
        "mosac のビルドがエラーで終了しました（終了コード: #{exit_status}）。"
      end

    %{
      status: :failed,
      exit_status: exit_status,
      duration_ms: duration_ms,
      output_name: output_name,
      artifact_size: nil,
      artifact_sha256: nil,
      artifact_result: nil,
      diagnostics: diagnostics,
      diagnostic_count: diagnostic_count,
      stdout: trimmed_stdout,
      stderr: trimmed_stderr,
      unmatched_stderr: ProcessHelper.format_unmatched_stderr(unmatched_lines),
      raw_output: raw_output,
      summary: summary
    }
  end

  defp partition_diagnostic_lines(stderr_lines, regexes, filename) do
    {diagnostics_rev, unmatched_rev} =
      Enum.reduce(stderr_lines, {[], []}, fn line, {diagnostics, unmatched} ->
        case match_diagnostic_line(line, regexes, filename) do
          {:ok, file, detail} -> {[{file, detail} | diagnostics], unmatched}
          :nomatch -> {diagnostics, [line | unmatched]}
        end
      end)

    {Enum.reverse(diagnostics_rev), Enum.reverse(unmatched_rev)}
  end

  defp match_diagnostic_line(line, regexes, filename) do
    case ProcessHelper.match_diagnostic_line(line, regexes) do
      {:ok, detail} -> {:ok, filename, detail}
      :nomatch -> match_mosac_line(line)
    end
  end

  defp match_mosac_line(line) do
    case Regex.run(@mosac_diagnostic_regex, line) do
      [_full, message] ->
        trimmed_msg = String.trim(message)

        if trimmed_msg == "" or mosac_info_message?(trimmed_msg) do
          :nomatch
        else
          {:ok, "mosac", trimmed_msg}
        end

      nil ->
        :nomatch
    end
  end

  defp mosac_info_message?(message) do
    Enum.any?(@mosac_info_prefixes, &String.starts_with?(message, &1))
  end

  defp run_in_work_dir(work_dir, source_code, config, watcher) do
    source_file_path = Path.join(work_dir, config.filename)

    with :ok <- ProcessHelper.check_watched_alive(watcher),
         :ok <- ProcessHelper.write_source_file(source_file_path, source_code),
         :ok <- ProcessHelper.check_watched_alive(watcher),
         :ok <-
           ProcessHelper.verify_tool_version(
             config.mosac_bin,
             work_dir,
             config.version_timeout,
             watcher,
             kill_tree: true
           ),
         :ok <- ProcessHelper.check_watched_alive(watcher) do
      run_mosac_process(work_dir, source_file_path, config, watcher)
    end
  end

  # POSIX シェル経由で stdout と stderr を完全分離して mosac build を実行する
  defp run_mosac_process(work_dir, source_file_path, config, watcher) do
    case System.find_executable("sh") do
      nil ->
        {:error, {:spawn_failed, :sh_not_found}}

      sh_bin ->
        stderr_token = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
        stderr_path = Path.join(work_dir, ".mosac_stderr_#{stderr_token}")

        started_at = System.monotonic_time(:millisecond)
        deadline = started_at + config.timeout

        mosac_args =
          ["build", config.filename, "-o", config.output_name] ++
            if(config.interactive, do: ["--interactive"], else: []) ++
            if(config.debug, do: ["--debug"], else: []) ++
            if(config.verbose, do: ["--verbose"], else: [])

        work_dir_charlist = String.to_charlist(work_dir)

        port_opts = [
          :binary,
          :exit_status,
          cd: work_dir_charlist,
          args: [
            "-c",
            ~s(stderr_path="$1"; shift; exec "$@" 2>"$stderr_path"),
            "--",
            stderr_path,
            config.mosac_bin | mosac_args
          ],
          env: [
            {~c"LANG", String.to_charlist(config.lang)},
            {~c"TMPDIR", work_dir_charlist},
            {~c"TMP", work_dir_charlist},
            {~c"TEMP", work_dir_charlist}
          ]
        ]

        with {:ok, port} <- ProcessHelper.safe_open_port(sh_bin, port_opts) do
          os_pid = ProcessHelper.fetch_os_pid(port)

          case ProcessHelper.collect_port_output(
                 port,
                 os_pid,
                 deadline,
                 config.max_output_bytes,
                 watcher,
                 timeout_reason: :timeout,
                 stderr_path: stderr_path,
                 kill_tree: true
               ) do
            {:ok, exit_status, stdout_buffer} ->
              remaining_bytes = config.max_output_bytes - byte_size(stdout_buffer)

              with {:ok, stderr_buffer} <-
                     ProcessHelper.read_bounded_file(stderr_path, remaining_bytes) do
                duration_ms = max(System.monotonic_time(:millisecond) - started_at, 0)

                finalize_build_result(
                  exit_status,
                  stdout_buffer,
                  stderr_buffer,
                  work_dir,
                  source_file_path,
                  duration_ms,
                  config,
                  watcher
                )
              end

            {:error, _reason} = error ->
              error
          end
        end
    end
  end

  defp finalize_build_result(
         0,
         stdout_buffer,
         stderr_buffer,
         work_dir,
         source_file_path,
         duration_ms,
         config,
         watcher
       ) do
    artifact_path = Path.join(work_dir, config.output_name)

    with {:ok, size} <- validate_artifact_file(artifact_path, config.max_artifact_bytes),
         {:ok, sha256} <- ProcessHelper.compute_file_sha256(artifact_path),
         :ok <- ProcessHelper.check_watched_alive(watcher),
         {:ok, artifact_result} <-
           invoke_on_artifact(config.on_artifact, artifact_path, %{
             output_name: config.output_name,
             size: size,
             sha256: sha256,
             interactive?: config.interactive,
             debug?: config.debug,
             verbose?: config.verbose
           }) do
      result =
        parse_output(0, stdout_buffer, stderr_buffer,
          filename: config.filename,
          file_path: source_file_path,
          output_name: config.output_name,
          duration_ms: duration_ms,
          artifact_size: size,
          artifact_sha256: sha256,
          artifact_result: artifact_result
        )

      case confirm_post_artifact_alive(watcher, config.on_artifact_cancel, artifact_result) do
        :ok -> {:ok, result}
        {:error, :cancelled} = cancelled -> cancelled
      end
    end
  end

  defp finalize_build_result(
         exit_status,
         stdout_buffer,
         stderr_buffer,
         _work_dir,
         source_file_path,
         duration_ms,
         config,
         _watcher
       ) do
    {:ok,
     parse_output(exit_status, stdout_buffer, stderr_buffer,
       filename: config.filename,
       file_path: source_file_path,
       output_name: config.output_name,
       duration_ms: duration_ms
     )}
  end

  defp confirm_post_artifact_alive(watcher, on_artifact_cancel, artifact_result) do
    case ProcessHelper.check_watched_alive(watcher) do
      :ok ->
        :ok

      {:error, :cancelled} ->
        invoke_on_artifact_cancel(on_artifact_cancel, artifact_result)
        {:error, :cancelled}
    end
  end

  defp invoke_on_artifact_cancel(nil, _artifact_result), do: :ok

  defp invoke_on_artifact_cancel(callback, artifact_result) when is_function(callback, 1) do
    try do
      _ = callback.(artifact_result)
      :ok
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end
  end

  # シンボリックリンクを排除し、通常ファイルかつサイズ範囲内であることを検証する
  defp validate_artifact_file(artifact_path, max_artifact_bytes) do
    case File.lstat(artifact_path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > 0 ->
        if size <= max_artifact_bytes do
          {:ok, size}
        else
          {:error, {:artifact_too_large, size, max_artifact_bytes}}
        end

      _other ->
        {:error, :artifact_missing}
    end
  end

  defp invoke_on_artifact(nil, _artifact_path, _metadata), do: {:ok, nil}

  defp invoke_on_artifact(callback, artifact_path, metadata) when is_function(callback, 2) do
    try do
      case callback.(artifact_path, metadata) do
        {:ok, value} -> {:ok, value}
        {:error, reason} -> {:error, {:artifact_callback_failed, reason}}
        other -> {:ok, other}
      end
    rescue
      e -> {:error, {:artifact_callback_failed, e}}
    catch
      kind, reason -> {:error, {:artifact_callback_failed, {kind, reason}}}
    end
  end

  defp validate_options(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, timeout} <- ProcessHelper.fetch_pos_integer(opts, :timeout, @default_timeout),
           {:ok, version_timeout} <-
             ProcessHelper.fetch_pos_integer(opts, :version_timeout, @default_version_timeout),
           {:ok, max_output_bytes} <-
             ProcessHelper.fetch_pos_integer(opts, :max_output_bytes, @default_max_output_bytes),
           {:ok, max_artifact_bytes} <-
             ProcessHelper.fetch_pos_integer(
               opts,
               :max_artifact_bytes,
               @default_max_artifact_bytes
             ),
           {:ok, owner} <- ProcessHelper.validate_owner(Keyword.get(opts, :owner)),
           {:ok, lang} <- ProcessHelper.validate_lang(Keyword.get(opts, :lang, @default_lang)),
           {:ok, filename} <-
             ProcessHelper.validate_pl_filename(Keyword.get(opts, :filename, @default_filename)),
           {:ok, output_name} <-
             validate_output_name(Keyword.get(opts, :output_name, @default_output_name), filename),
           {:ok, interactive} <- validate_boolean(Keyword.get(opts, :interactive, false)),
           {:ok, debug} <- validate_boolean(Keyword.get(opts, :debug, false)),
           {:ok, verbose} <- validate_boolean(Keyword.get(opts, :verbose, false)),
           {:ok, on_artifact} <- validate_on_artifact(Keyword.get(opts, :on_artifact)),
           {:ok, on_artifact_cancel} <-
             validate_on_artifact_cancel(Keyword.get(opts, :on_artifact_cancel)),
           {:ok, mosac_bin} <- resolve_mosac_bin(opts) do
        {:ok,
         %{
           timeout: timeout,
           version_timeout: version_timeout,
           max_output_bytes: max_output_bytes,
           max_artifact_bytes: max_artifact_bytes,
           owner: owner,
           lang: lang,
           filename: filename,
           output_name: output_name,
           interactive: interactive,
           debug: debug,
           verbose: verbose,
           on_artifact: on_artifact,
           on_artifact_cancel: on_artifact_cancel,
           mosac_bin: mosac_bin
         }}
      end
    else
      {:error, :invalid_options}
    end
  end

  defp validate_boolean(value) when is_boolean(value), do: {:ok, value}
  defp validate_boolean(_invalid), do: {:error, :invalid_options}

  defp validate_on_artifact(nil), do: {:ok, nil}
  defp validate_on_artifact(fun) when is_function(fun, 2), do: {:ok, fun}
  defp validate_on_artifact(_invalid), do: {:error, :invalid_options}

  defp validate_on_artifact_cancel(nil), do: {:ok, nil}
  defp validate_on_artifact_cancel(fun) when is_function(fun, 1), do: {:ok, fun}
  defp validate_on_artifact_cancel(_invalid), do: {:error, :invalid_options}

  defp resolve_mosac_bin(opts) do
    case Keyword.get(opts, :mosac_bin) do
      nil -> MosaBin.resolve_mosac()
      path when is_binary(path) -> MosaBin.resolve_tool_path(:mosac, path)
      _other -> {:error, :invalid_mosac_bin}
    end
  end
end
