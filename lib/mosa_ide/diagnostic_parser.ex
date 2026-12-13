defmodule MosaIde.DiagnosticParser do
  @moduledoc """
  `mosa`（`consult`）・`mosatest`・`mosac` のエラー／診断出力から、
  エディタ対象ファイル（既定: `main.pl`）の行番号・列番号・重要度・メッセージを
  統一形式へ構造化抽出するパーサーモジュールです。

  - 対象ファイル以外（標準ライブラリ `.pl` や `mosac` 本体メッセージ等）は除外し、
    エディタ上の誤った行へ波線マーカーが表示されるのを防ぎます。
  - 行番号・列番号の整数範囲検証と上限クランプ、件数上限・メッセージ長上限、
    不正 UTF-8 および ANSI エスケープの無害化を行います。
  """

  alias MosaIde.ProcessHelper

  @default_filename "main.pl"
  @default_max_diagnostics 100
  @default_max_message_chars 500
  @max_input_lines 2_000
  @max_line_number 1_000_000
  @max_column_number 100_000

  @ansi_escape_regex ~r/\x1B\[[0-9;?]*[ -\/]*[@-~]/
  @file_location_regex ~r/^\s*(?:(?:mosa|mosatest|mosac)\s*[:：]\s*)?(?:(?:error|warning|エラー|警告|注意)\s*[:：]\s*)?((?:[A-Za-z]:[\/\\][^\r\n:]*|[^\r\n:：]+?)):(\d+)(?::(\d+)(?:-(\d+))?)?[:：]\s*(.*)$/iu
  @detail_location_regex ~r/^\s*(\d+)(?::(\d+)(?:-(\d+))?)?[:：]\s*(.*)$/u
  @en_line_col_regex ~r/\bline\s+(\d+)(?:\s*[,:]?\s*(?:col(?:umn)?|char(?:acter)?)\s+(\d+))?/i
  @ja_line_col_regex ~r/(\d+)\s*行目(?:\s*[、,：:\s]\s*(\d+)\s*列目?)?/u
  @other_pl_file_regex ~r/(?:^|[\s"'(\[\/\\])([A-Za-z0-9_.\-\p{L}]+\.pl)(?=$|[\s"'\)\]:,：])/u
  @warning_prefix_regex ~r/^(?:(?:mosa|mosatest|mosac)\s*[:：]\s*)?(?:warning|警告|注意)(?:\b|\s*[:：\-])/iu
  # ファイル名を伴わない `line N` / `N行目` を対象ファイルの行とみなすのは、構文エラー表記で始まる行に限定する
  @implicit_syntax_error_regex ~r/^(?:(?:mosa|mosatest|mosac)\s*[:：]\s*)?(?:(?:error|エラー)\s*[:：]\s*)?(?:syntax\s+error|構文エラー)/iu
  # ファイル名の後には失敗したゴールも出力される。位置表記または診断種別で始まる場合だけ行番号を探す。
  @detail_diagnostic_prefix_regex ~r/^(?:(?:mosa|mosatest|mosac)\s*[:：]\s*)?(?:(?:error|warning|エラー|警告|注意)\s*[:：\-]|line\s+\d+\b|\d+\s*行目(?=[\s、,：:]|$))/iu

  @type source :: :consult | :debug | :test | :build
  @type severity :: :error | :warning

  @type diagnostic :: %{
          source: source(),
          severity: severity(),
          line: pos_integer(),
          column: pos_integer() | nil,
          end_column: pos_integer() | nil,
          message: String.t()
        }

  @type monaco_marker :: %{
          source: String.t(),
          severity: String.t(),
          line: pos_integer(),
          column: pos_integer() | nil,
          end_column: pos_integer() | nil,
          message: String.t()
        }

  @doc """
  `MosaIde.Session.consult/3` の失敗メッセージ（または `{:consult_failed, message}`）から
  対象ファイルの診断一覧を抽出します。
  """
  @spec parse_consult(String.t() | {:consult_failed, String.t()} | term(), keyword()) ::
          [diagnostic()]
  def parse_consult(input, opts \\ [])

  def parse_consult({:consult_failed, message}, opts) when is_binary(message) do
    parse_consult(message, opts)
  end

  def parse_consult(message, opts) when is_binary(message) and is_list(opts) do
    config = build_config(opts)

    message
    |> normalize_lines()
    |> Enum.flat_map(&parse_text_line(&1, :consult, config, true))
    |> finalize_diagnostics(config)
  end

  def parse_consult(_other, _opts), do: []

  @doc """
  `consult` 成功時の読み込み出力から、対象ファイルを明示した警告（`:warning`）だけを抽出します。

  成功時の出力にはユーザープログラムの出力も混在しうるため、ファイル名を伴わない
  `line N` 形式のフォールバック解析は行わず、エラー扱いの行も除外します。
  """
  @spec parse_consult_warnings(String.t() | term(), keyword()) :: [diagnostic()]
  def parse_consult_warnings(output, opts \\ [])

  def parse_consult_warnings(output, opts) when is_binary(output) and is_list(opts) do
    config = build_config(opts)

    output
    |> normalize_lines()
    |> Enum.flat_map(&parse_text_line(&1, :consult, config, false))
    |> only_warnings()
    |> finalize_diagnostics(config)
  end

  def parse_consult_warnings(_other, _opts), do: []

  @doc """
  `MosaIde.TestRunner.run/2` の結果マップから対象ファイルの診断一覧を抽出します。
  """
  @spec parse_test_result(map() | term(), keyword()) :: [diagnostic()]
  def parse_test_result(result, opts \\ [])

  # 合格時も mosatest の警告（未使用変数など）は表示するため、警告だけを残す
  def parse_test_result(%{status: :passed} = result, opts) when is_list(opts) do
    result
    |> do_parse_test_result(opts)
    |> only_warnings()
  end

  def parse_test_result(%{} = result, opts) when is_list(opts) do
    do_parse_test_result(result, opts)
  end

  def parse_test_result(_other, _opts), do: []

  defp do_parse_test_result(result, opts) do
    config = build_config(opts)
    failures = Map.get(result, :failures) || []
    unmatched_stderr = Map.get(result, :unmatched_stderr) || ""

    from_failures =
      if is_list(failures) do
        Enum.flat_map(failures, &parse_structured_entry(&1, :test, config))
      else
        []
      end

    from_stderr =
      if is_binary(unmatched_stderr) do
        unmatched_stderr
        |> normalize_lines()
        |> Enum.flat_map(&parse_text_line(&1, :test, config, false))
      else
        []
      end

    (from_failures ++ from_stderr)
    |> finalize_diagnostics(config)
  end

  @doc """
  `MosaIde.Builder.build/2` の結果マップから対象ファイルの診断一覧を抽出します。
  """
  @spec parse_build_result(map() | term(), keyword()) :: [diagnostic()]
  def parse_build_result(result, opts \\ [])

  # ビルド成功時も mosac の警告は表示するため、警告だけを残す
  def parse_build_result(%{status: :succeeded} = result, opts) when is_list(opts) do
    result
    |> do_parse_build_result(opts)
    |> only_warnings()
  end

  def parse_build_result(%{} = result, opts) when is_list(opts) do
    do_parse_build_result(result, opts)
  end

  def parse_build_result(_other, _opts), do: []

  defp do_parse_build_result(result, opts) do
    config = build_config(opts)
    diagnostics = Map.get(result, :diagnostics) || []
    unmatched_stderr = Map.get(result, :unmatched_stderr) || ""

    from_diagnostics =
      if is_list(diagnostics) do
        Enum.flat_map(diagnostics, &parse_structured_entry(&1, :build, config))
      else
        []
      end

    from_stderr =
      if is_binary(unmatched_stderr) do
        unmatched_stderr
        |> normalize_lines()
        |> Enum.flat_map(&parse_text_line(&1, :build, config, false))
      else
        []
      end

    (from_diagnostics ++ from_stderr)
    |> finalize_diagnostics(config)
  end

  @doc """
  診断構造体リストを LiveView `push_event` 向けの JSON 互換マーカー配列へ変換します。
  """
  @spec to_monaco_markers([diagnostic()]) :: [monaco_marker()]
  def to_monaco_markers(diagnostics) when is_list(diagnostics) do
    Enum.map(diagnostics, fn diag ->
      %{
        source: Atom.to_string(diag.source),
        severity: Atom.to_string(diag.severity),
        line: diag.line,
        column: diag.column,
        end_column: diag.end_column,
        message: diag.message
      }
    end)
  end

  # --- 内部パーサー実装 ---

  defp build_config(opts) do
    filename =
      case Keyword.get(opts, :filename, @default_filename) do
        name when is_binary(name) and name != "" -> name
        _other -> @default_filename
      end

    max_diagnostics =
      case Keyword.get(opts, :max_diagnostics, @default_max_diagnostics) do
        n when is_integer(n) and n > 0 -> min(n, @default_max_diagnostics)
        _other -> @default_max_diagnostics
      end

    max_message_chars =
      case Keyword.get(opts, :max_message_chars, @default_max_message_chars) do
        n when is_integer(n) and n >= 16 -> min(n, @default_max_message_chars)
        _other -> @default_max_message_chars
      end

    %{
      filename: filename,
      inline_location_regex: build_inline_location_regex(filename),
      max_diagnostics: max_diagnostics,
      max_message_chars: max_message_chars
    }
  end

  # 行頭に前置句がある `…: main.pl:L:C: msg` 形式を拾うため、対象ファイル名を明示した行内検索用の正規表現を組み立てる。
  # ファイル名の直前は行頭・空白・引用符・括弧・パス区切りに限定し、`foo_main.pl` 等の類似名を除外する。
  defp build_inline_location_regex(filename) do
    Regex.compile!(
      "(?:^|[\\s\"'(\\[])((?:[A-Za-z]:)?(?:[^\\s\"'()\\[\\]:：]*[\\/\\\\])?" <>
        Regex.escape(filename) <>
        ")[\"']?:(\\d+)(?::(\\d+)(?:-(\\d+))?)?[:：]\\s*(.*)$",
      "u"
    )
  end

  defp normalize_lines(binary) when is_binary(binary) do
    binary
    |> ProcessHelper.normalize_newlines()
    |> strip_ansi()
    |> ProcessHelper.split_lines()
    |> Enum.take(@max_input_lines)
  end

  defp strip_ansi(text) when is_binary(text) do
    Regex.replace(@ansi_escape_regex, text, "")
  end

  defp parse_structured_entry(%{file: file, detail: detail}, source, config)
       when is_binary(file) and is_binary(detail) do
    if matches_target_filename?(file, config.filename) do
      clean_detail = detail |> ProcessHelper.normalize_newlines() |> strip_ansi() |> String.trim()

      case parse_detail_location(clean_detail, source, config) do
        {:ok, diag} ->
          [diag]

        :nomatch ->
          if Regex.match?(@implicit_syntax_error_regex, clean_detail) or
               Regex.match?(@detail_diagnostic_prefix_regex, clean_detail) do
            parse_fallback_line_pattern(clean_detail, source, config)
          else
            []
          end
      end
    else
      []
    end
  end

  defp parse_structured_entry(_other, _source, _config), do: []

  defp parse_detail_location(detail, source, config) do
    case Regex.run(@detail_location_regex, detail) do
      [_full, line_str, col_str, end_col_str, raw_msg] ->
        build_diagnostic(source, line_str, col_str, end_col_str, raw_msg, detail, config)

      nil ->
        :nomatch
    end
  end

  defp parse_text_line(raw_line, source, config, allow_implicit_file?) do
    line = String.trim(raw_line)

    if line == "" do
      []
    else
      case Regex.run(@file_location_regex, line) do
        [_full, path_token, line_str, col_str, end_col_str, raw_msg] ->
          if matches_target_filename?(path_token, config.filename) do
            severity_hint = detect_severity_from_line_prefix(line, raw_msg)

            case build_diagnostic(
                   source,
                   line_str,
                   col_str,
                   end_col_str,
                   raw_msg,
                   line,
                   config,
                   severity_hint
                 ) do
              {:ok, diag} -> [diag]
              :nomatch -> []
            end
          else
            if prefix_phrase_token?(path_token, config.filename) do
              parse_inline_or_implicit(line, source, config, allow_implicit_file?)
            else
              []
            end
          end

        nil ->
          parse_inline_or_implicit(line, source, config, allow_implicit_file?)
      end
    end
  end

  # 行頭固定の正規表現が「前置句（空白を含む語句）」をパスとして捕捉した場合のみ行内検索へ回す。
  # `lists.pl:42:3: ... main.pl:14:1` のように他ファイルが発生源の行は引き続き除外する。
  defp prefix_phrase_token?(path_token, target_filename) do
    String.match?(path_token, ~r/\s/u) and
      not mentions_other_pl_file?(path_token, target_filename)
  end

  defp parse_inline_or_implicit(line, source, config, allow_implicit_file?) do
    case Regex.run(config.inline_location_regex, line) do
      [_full, _path_token, line_str, col_str, end_col_str, raw_msg] ->
        severity_hint = detect_severity_from_line_prefix(line, raw_msg)

        case build_diagnostic(
               source,
               line_str,
               col_str,
               end_col_str,
               raw_msg,
               line,
               config,
               severity_hint
             ) do
          {:ok, diag} -> [diag]
          :nomatch -> []
        end

      nil ->
        if allow_implicit_file? and Regex.match?(@implicit_syntax_error_regex, line) and
             not mentions_other_pl_file?(line, config.filename) do
          parse_fallback_line_pattern(line, source, config)
        else
          []
        end
    end
  end

  defp parse_fallback_line_pattern(text, source, config) do
    cond do
      match = Regex.run(@en_line_col_regex, text) ->
        [_full, line_str | rest] = match
        col_str = List.first(rest) || ""

        case build_diagnostic(source, line_str, col_str, "", text, text, config) do
          {:ok, diag} -> [diag]
          :nomatch -> []
        end

      match = Regex.run(@ja_line_col_regex, text) ->
        [_full, line_str | rest] = match
        col_str = List.first(rest) || ""

        case build_diagnostic(source, line_str, col_str, "", text, text, config) do
          {:ok, diag} -> [diag]
          :nomatch -> []
        end

      true ->
        []
    end
  end

  defp build_diagnostic(
         source,
         line_str,
         col_str,
         end_col_str,
         raw_msg,
         fallback_msg,
         config,
         severity_override \\ nil
       ) do
    with {:ok, line} <- parse_pos_int(line_str, @max_line_number) do
      column = parse_optional_pos_int(col_str, @max_column_number)
      end_column = parse_optional_end_column(end_col_str, column, @max_column_number)

      message_source =
        case String.trim(raw_msg) do
          "" -> String.trim(fallback_msg)
          trimmed -> trimmed
        end

      if message_source == "" do
        :nomatch
      else
        severity = severity_override || detect_severity(message_source)

        {:ok,
         %{
           source: source,
           severity: severity,
           line: line,
           column: column,
           end_column: end_column,
           message: truncate_message(message_source, config.max_message_chars)
         }}
      end
    else
      :error -> :nomatch
    end
  end

  defp parse_pos_int(str, max_value) when is_binary(str) and str != "" do
    case Integer.parse(str) do
      {val, ""} when val >= 1 -> {:ok, min(val, max_value)}
      _invalid -> :error
    end
  end

  defp parse_pos_int(_other, _max_value), do: :error

  defp parse_optional_pos_int("", _max_value), do: nil

  defp parse_optional_pos_int(str, max_value) when is_binary(str) do
    case parse_pos_int(str, max_value) do
      {:ok, val} -> val
      :error -> nil
    end
  end

  defp parse_optional_pos_int(_other, _max_value), do: nil

  defp parse_optional_end_column("", _column, _max_value), do: nil
  defp parse_optional_end_column(_end_str, nil, _max_value), do: nil

  defp parse_optional_end_column(end_str, column, max_value)
       when is_binary(end_str) and is_integer(column) do
    case parse_pos_int(end_str, max_value) do
      {:ok, end_col} when end_col >= column -> end_col
      _invalid -> nil
    end
  end

  defp detect_severity_from_line_prefix(full_line, raw_msg) do
    trimmed_line = String.trim_leading(full_line)

    cond do
      Regex.match?(@warning_prefix_regex, trimmed_line) -> :warning
      Regex.match?(@warning_prefix_regex, String.trim_leading(raw_msg)) -> :warning
      true -> :error
    end
  end

  defp detect_severity(message) when is_binary(message) do
    if Regex.match?(@warning_prefix_regex, String.trim_leading(message)) do
      :warning
    else
      :error
    end
  end

  defp matches_target_filename?(path_token, target_filename)
       when is_binary(path_token) and is_binary(target_filename) do
    cleaned =
      path_token
      |> String.trim()
      |> String.trim("\"")
      |> String.trim("'")

    cond do
      cleaned == target_filename ->
        true

      String.ends_with?(cleaned, "/" <> target_filename) ->
        true

      String.ends_with?(cleaned, "\\" <> target_filename) ->
        true

      true ->
        false
    end
  end

  defp mentions_other_pl_file?(text, target_filename) do
    @other_pl_file_regex
    |> Regex.scan(text)
    |> Enum.any?(fn
      [_full, found] -> found != target_filename
      _other -> false
    end)
  end

  defp truncate_message(message, max_chars) when is_binary(message) do
    if String.length(message) <= max_chars do
      message
    else
      String.slice(message, 0, max_chars - 3) <> "..."
    end
  end

  defp only_warnings(diagnostics) do
    Enum.filter(diagnostics, &(&1.severity == :warning))
  end

  defp finalize_diagnostics(diagnostics, config) do
    diagnostics
    |> Enum.uniq_by(fn diag ->
      {diag.source, diag.severity, diag.line, diag.column, diag.end_column, diag.message}
    end)
    |> Enum.take(config.max_diagnostics)
  end
end
