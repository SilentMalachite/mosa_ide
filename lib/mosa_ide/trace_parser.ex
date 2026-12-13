defmodule MosaIde.TraceParser do
  @moduledoc """
  `mosa` インタプリタ（`MOSA_TRANSCRIPT=1`）が出力するデバッガポート行、
  ゴールスタック（`g` コマンド出力）、プロンプト、選択点プロンプトを解析する
  純粋関数モジュールです。

  日本語ロケール（`呼出` / `成功` / `再試行` / `失敗` / `例外`）および
  英語ロケール（`Call` / `Exit` / `Redo` / `Fail` / `Exception`）の両方を統一的に扱います。
  """

  alias MosaIde.{ProcessHelper, PrologLexer}

  @type port_type :: :call | :exit | :redo | :fail | :exception

  @type prompt_mode :: :normal | :trace | :debug

  @type trace_entry :: %{
          port: port_type(),
          depth: pos_integer(),
          goal: String.t(),
          leashed?: boolean(),
          raw: String.t()
        }

  @type goal_frame :: %{
          depth: pos_integer(),
          goal: String.t()
        }

  @type parse_chunk_result :: %{
          entries: [trace_entry()],
          output_lines: [String.t()],
          leashed_entry: trace_entry() | nil,
          prompt: prompt_mode() | nil
        }

  @port_names %{
    "Call" => :call,
    "呼出" => :call,
    "Exit" => :exit,
    "成功" => :exit,
    "Redo" => :redo,
    "再試行" => :redo,
    "Fail" => :fail,
    "失敗" => :fail,
    "Exception" => :exception,
    "例外" => :exception
  }

  @port_labels %{
    call: "Call",
    exit: "Exit",
    redo: "Redo",
    fail: "Fail",
    exception: "Exception"
  }

  @port_labels_ja %{
    call: "呼出",
    exit: "成功",
    redo: "再試行",
    fail: "失敗",
    exception: "例外"
  }

  @prompts [
    {"[trace] ?- ", :trace},
    {"[debug] ?- ", :debug},
    {"?- ", :normal}
  ]

  @port_line_regex ~r/^ (呼出|成功|再試行|失敗|例外|Call|Exit|Redo|Fail|Exception): \(([1-9]\d*)\) (.+)$/
  @port_prefix_regex ~r/ (?:呼出|成功|再試行|失敗|例外|Call|Exit|Redo|Fail|Exception): \([1-9]\d*\) /
  @goal_stack_regex ~r/^ \(([1-9]\d*)\) (.+)$/
  @choice_binding_regex ~r/[A-Z_][\p{L}\p{N}_]* = .+$/u

  @doc """
  デバッガのポート行 1 行を解析し、構造化されたトレースエントリを返します。

  日本語および英語の 5 ポート種別（Call / Exit / Redo / Fail / Exception）に対応し、
  行末が `" ? "` または `" ?"` の場合は停止待機中（`leashed?: true`）と判定します。
  複数行入力やポート形式に一致しない行、ゴールが空・空白のみの場合は `:nomatch` を返します。
  """
  @spec parse_port_line(binary()) :: {:ok, trace_entry()} | :nomatch
  def parse_port_line(line) when is_binary(line) do
    line
    |> normalize_text()
    |> strip_single_trailing_newline()
    |> parse_cleaned_port_line()
  end

  @doc """
  改行なし `write/1` 等の標準出力と同一行に連結されたデバッガポート行を分離します。

  行内に複数のポート開始パターンが含まれる場合は、ゴール内のシングルクォートが
  Prolog 規則に従って正しく閉じている最右の候補を優先採用します。
  """
  @spec split_inline_port(binary()) :: {:ok, String.t(), trace_entry()} | :nomatch
  def split_inline_port(line) when is_binary(line) do
    line
    |> normalize_text()
    |> strip_single_trailing_newline()
    |> split_cleaned_inline_port()
  end

  @doc """
  `g` コマンド（ゴールスタック表示）の出力テキストから開いているゴールのフレーム一覧を抽出します。
  """
  @spec parse_goal_stack(binary()) :: [goal_frame()]
  def parse_goal_stack(text) when is_binary(text) do
    text
    |> normalize_text()
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case Regex.run(@goal_stack_regex, line) do
        [_full, depth_str, goal] ->
          if String.trim(goal) == "" do
            []
          else
            [%{depth: String.to_integer(depth_str), goal: goal}]
          end

        nil ->
          []
      end
    end)
  end

  @doc """
  出力バッファ末尾の `mosa` REPL プロンプト（`?- `, `[trace] ?- `, `[debug] ?- `）を検出します。

  行頭一致または直前が改行の場合のみプロンプトとして認識し、その手前までの本文と
  プロンプトモードを返します。
  """
  @spec detect_prompt(binary()) :: {:ok, prompt_mode(), String.t()} | :nomatch
  def detect_prompt(buffer) when is_binary(buffer) do
    buffer
    |> normalize_text()
    |> detect_normalized_prompt()
  end

  @doc """
  デバッガ実行中の出力チャンク（またはログ文字列）を解析し、ポートエントリ・通常出力行・
  現在停止中のポートエントリ・検出されたプロンプトモードをまとめて返します。
  """
  @spec parse_chunk(binary()) :: parse_chunk_result()
  def parse_chunk(text) when is_binary(text) do
    normalized = normalize_text(text)

    {prompt, body} =
      case detect_normalized_prompt(normalized) do
        {:ok, mode, body} -> {mode, body}
        :nomatch -> {nil, normalized}
      end

    if body == "" do
      %{entries: [], output_lines: [], leashed_entry: nil, prompt: prompt}
    else
      trailing_newline? = String.ends_with?(body, "\n")
      lines = body |> strip_single_trailing_newline() |> String.split("\n")

      {entries_rev, output_rev, last_kind} =
        Enum.reduce(lines, {[], [], nil}, fn line, {entries_acc, output_acc, _last} ->
          case split_cleaned_inline_port(line) do
            {:ok, "", entry} ->
              {[entry | entries_acc], output_acc, {:port, entry}}

            {:ok, prefix, entry} ->
              {[entry | entries_acc], [prefix | output_acc], {:port, entry}}

            :nomatch ->
              {entries_acc, [line | output_acc], :output}
          end
        end)

      leashed_entry =
        case {prompt, trailing_newline?, last_kind} do
          {nil, false, {:port, %{leashed?: true} = entry}} -> entry
          _other -> nil
        end

      %{
        entries: Enum.reverse(entries_rev),
        output_lines: Enum.reverse(output_rev),
        leashed_entry: leashed_entry,
        prompt: prompt
      }
    end
  end

  @doc """
  ポート種別に対応する英語ラベル文字列（`"Call"`, `"Exit"` 等）を返します。
  """
  @spec port_label(port_type()) :: String.t()
  def port_label(port) when is_map_key(@port_labels, port) do
    Map.fetch!(@port_labels, port)
  end

  @doc """
  ポート種別に対応する日本語ラベル文字列（`"呼出"`, `"成功"` 等）を返します。
  """
  @spec port_label_ja(port_type()) :: String.t()
  def port_label_ja(port) when is_map_key(@port_labels_ja, port) do
    Map.fetch!(@port_labels_ja, port)
  end

  @doc """
  Prolog クエリ文字列から、`mosa` のトップレベル回答に表示される名前付き自由変数名を
  出現順（重複なし）で抽出します。

  クォート文字列（`'...'` / `"..."` / `` `...` ``）、コメント（`%` / `/* ... */`）、
  文字コード記法（`0'X` 等）、数値リテラル（`0xFF`, `16'FF`, `1.0E5` 等）、および無名変数 `_` は除外します。
  """
  @spec extract_query_variables(binary()) :: [String.t()]
  def extract_query_variables(query) when is_binary(query) do
    query
    |> normalize_text()
    |> scan_vars(:normal, false, [], MapSet.new())
    |> Enum.reverse()
  end

  @doc """
  出力テキストが選択点プロンプト（ピリオドなしの `"true"` または変数束縛出力で
  次解入力 `;` / Enter を待機している状態）かを判定します。

  ## オプション
  - `:vars` - クエリ内の自由変数名リスト（`extract_query_variables/1` の結果）。
    指定時は自由変数なしクエリなら `"true"` 末尾、ありクエリなら先頭変数名による
    `"<Var> = ..."` 出力のみを選択点候補として厳密判定し、偽陽性を抑止します。
  """
  @spec choice_prompt?(binary(), keyword()) :: boolean()
  def choice_prompt?(text, opts \\ []) when is_binary(text) and is_list(opts) do
    normalized = normalize_text(text)

    cond do
      normalized == "" ->
        false

      String.ends_with?(normalized, "\n") ->
        false

      detect_normalized_prompt(normalized) != :nomatch ->
        false

      true ->
        last_line =
          normalized
          |> String.split("\n")
          |> List.last()

        split_cleaned_inline_port(last_line) == :nomatch and
          not ends_with_full_stop_period?(last_line) and
          matches_choice_line?(last_line, Keyword.get(opts, :vars))
    end
  end

  defp parse_cleaned_port_line(cleaned) do
    if String.contains?(cleaned, "\n") do
      :nomatch
    else
      case Regex.run(@port_line_regex, cleaned) do
        [_full, port_name, depth_str, rest] ->
          {goal, leashed?} = extract_goal_and_leash(rest)

          if String.trim(goal) == "" do
            :nomatch
          else
            {:ok,
             %{
               port: Map.fetch!(@port_names, port_name),
               depth: String.to_integer(depth_str),
               goal: goal,
               leashed?: leashed?,
               raw: cleaned
             }}
          end

        nil ->
          :nomatch
      end
    end
  end

  defp extract_goal_and_leash(rest) do
    cond do
      String.ends_with?(rest, " ? ") ->
        {binary_part(rest, 0, byte_size(rest) - 3), true}

      String.ends_with?(rest, " ?") ->
        {binary_part(rest, 0, byte_size(rest) - 2), true}

      true ->
        {rest, false}
    end
  end

  defp split_cleaned_inline_port(cleaned) do
    if String.contains?(cleaned, "\n") do
      :nomatch
    else
      candidates =
        @port_prefix_regex
        |> Regex.scan(cleaned, return: :index)
        |> Enum.reverse()
        |> Enum.flat_map(fn [{pos, _len}] ->
          part = binary_part(cleaned, pos, byte_size(cleaned) - pos)

          case parse_cleaned_port_line(part) do
            {:ok, entry} -> [{pos, entry}]
            :nomatch -> []
          end
        end)

      choose_inline_candidate(cleaned, candidates)
    end
  end

  defp choose_inline_candidate(_cleaned, []), do: :nomatch

  defp choose_inline_candidate(cleaned, candidates) do
    # 候補は右から順に並ぶ。行頭のポートはゴールが途中でも採用する。
    preferred =
      Enum.find(candidates, fn {pos, entry} -> pos == 0 or balanced_single_quotes?(entry.goal) end)

    {pos, entry} = preferred || hd(candidates)
    prefix = binary_part(cleaned, 0, pos)

    # 最右候補へのフォールバック時、X = ' Call: (1) foo' の引用内はポートではない。
    if is_nil(preferred) and inside_quoted_binding?(prefix) do
      :nomatch
    else
      {:ok, prefix, entry}
    end
  end

  defp inside_quoted_binding?(prefix) do
    case Regex.run(@choice_binding_regex, prefix) do
      [binding] -> not balanced_single_quotes?(binding)
      nil -> false
    end
  end

  defp detect_normalized_prompt(normalized) do
    Enum.find_value(@prompts, :nomatch, fn {prompt, mode} ->
      cond do
        normalized == prompt ->
          {:ok, mode, ""}

        String.ends_with?(normalized, "\n" <> prompt) ->
          prefix_len = byte_size(normalized) - byte_size(prompt) - 1
          {:ok, mode, binary_part(normalized, 0, prefix_len)}

        true ->
          nil
      end
    end)
  end

  # Prolog のシングルクォート規則に従い、クォート外の 0' 文字コード記法・
  # 基数付き整数リテラル（<2..36>'<digits>）とクォート内の '' / \ エスケープを考慮して判定する
  defp balanced_single_quotes?(text) when is_binary(text) do
    scan_quotes(text, :outside, false)
  end

  defp scan_quotes("", :outside, _prev_ident?), do: true
  defp scan_quotes("", :inside, _prev_ident?), do: false

  defp scan_quotes(<<"0'", _::binary>> = bin, :outside, false) do
    case PrologLexer.consume_char_code_literal(bin) do
      {:ok, _literal, rest} ->
        scan_quotes(rest, :outside, false)

      :nomatch ->
        <<"0", rest::binary>> = bin
        scan_quotes(rest, :outside, true)
    end
  end

  defp scan_quotes(<<c, _::binary>> = bin, :outside, false) when c in ?0..?9 do
    case PrologLexer.consume_radix_integer_literal(bin) do
      {:ok, _literal, rest} ->
        scan_quotes(rest, :outside, true)

      :nomatch ->
        <<_digit, rest::binary>> = bin
        scan_quotes(rest, :outside, true)
    end
  end

  defp scan_quotes(<<"'", rest::binary>>, :outside, _prev_ident?) do
    scan_quotes(rest, :inside, false)
  end

  defp scan_quotes(<<c::utf8, rest::binary>>, :outside, _prev_ident?) do
    scan_quotes(rest, :outside, PrologLexer.ident_char?(c))
  end

  defp scan_quotes(<<_byte, rest::binary>>, :outside, _prev_ident?) do
    scan_quotes(rest, :outside, false)
  end

  defp scan_quotes(<<"\\", _::binary>> = bin, :inside, _prev_ident?) do
    case PrologLexer.consume_quote_escape(bin) do
      {:ok, _esc_seq, rest} ->
        scan_quotes(rest, :inside, false)

      :nomatch ->
        <<"\\", rest::binary>> = bin
        scan_quotes(rest, :inside, false)
    end
  end

  defp scan_quotes(<<"''", rest::binary>>, :inside, _prev_ident?) do
    scan_quotes(rest, :inside, false)
  end

  defp scan_quotes(<<"'", rest::binary>>, :inside, _prev_ident?) do
    scan_quotes(rest, :outside, false)
  end

  defp scan_quotes(<<_c::utf8, rest::binary>>, :inside, _prev_ident?) do
    scan_quotes(rest, :inside, false)
  end

  defp scan_quotes(<<_byte, rest::binary>>, :inside, _prev_ident?) do
    scan_quotes(rest, :inside, false)
  end

  # 末尾が "." であり、直前文字が graphic 記号でない場合のみ確定ピリオド（full-stop）とみなす
  defp ends_with_full_stop_period?("."), do: true

  defp ends_with_full_stop_period?(line) when is_binary(line) do
    size = byte_size(line)

    if size >= 2 and :binary.at(line, size - 1) == ?. do
      not PrologLexer.graphic_char?(:binary.at(line, size - 2))
    else
      false
    end
  end

  defp matches_choice_line?(last_line, []) do
    String.ends_with?(last_line, "true")
  end

  defp matches_choice_line?(last_line, [first_var | _rest]) when is_binary(first_var) do
    case String.split(last_line, "#{first_var} = ", parts: 2) do
      [_prefix, rhs] -> rhs != ""
      _other -> false
    end
  end

  defp matches_choice_line?(last_line, _nil_or_other) do
    String.ends_with?(last_line, "true") or Regex.match?(@choice_binding_regex, last_line)
  end

  # クエリ文字列から名前付き自由変数名を単一パスで抽出する字句スキャナ
  defp scan_vars("", _state, _prev_ident?, vars_rev, _seen), do: vars_rev

  defp scan_vars("/*" <> rest, :normal, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :block_comment, false, vars_rev, seen)
  end

  defp scan_vars("%" <> rest, :normal, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :line_comment, false, vars_rev, seen)
  end

  defp scan_vars(<<"0'", _::binary>> = bin, :normal, false, vars_rev, seen) do
    case PrologLexer.consume_char_code_literal(bin) do
      {:ok, _literal, rest} ->
        scan_vars(rest, :normal, false, vars_rev, seen)

      :nomatch ->
        <<"0", rest::binary>> = bin
        scan_vars(rest, :normal, true, vars_rev, seen)
    end
  end

  defp scan_vars(<<c, _::binary>> = bin, :normal, false, vars_rev, seen) when c in ?0..?9 do
    case PrologLexer.consume_radix_integer_literal(bin) do
      {:ok, _literal, rest} ->
        scan_vars(rest, :normal, true, vars_rev, seen)

      :nomatch ->
        <<_digit, rest::binary>> = bin
        scan_vars(rest, :normal, true, vars_rev, seen)
    end
  end

  defp scan_vars("'" <> rest, :normal, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :single_quote, false, vars_rev, seen)
  end

  defp scan_vars("\"" <> rest, :normal, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :double_quote, false, vars_rev, seen)
  end

  defp scan_vars("`" <> rest, :normal, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :back_quote, false, vars_rev, seen)
  end

  defp scan_vars(<<c::utf8, rest::binary>>, :normal, false, vars_rev, seen)
       when c in ?A..?Z or c == ?_ do
    {var_name, after_var} = take_ident_chars(rest, [<<c::utf8>>])

    {next_vars_rev, next_seen} =
      if var_name == "_" or MapSet.member?(seen, var_name) do
        {vars_rev, seen}
      else
        {[var_name | vars_rev], MapSet.put(seen, var_name)}
      end

    scan_vars(after_var, :normal, true, next_vars_rev, next_seen)
  end

  defp scan_vars(<<c::utf8, rest::binary>>, :normal, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :normal, PrologLexer.ident_char?(c), vars_rev, seen)
  end

  defp scan_vars(<<_byte, rest::binary>>, :normal, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :normal, false, vars_rev, seen)
  end

  defp scan_vars("\n" <> rest, :line_comment, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :normal, false, vars_rev, seen)
  end

  defp scan_vars(<<_c::utf8, rest::binary>>, :line_comment, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :line_comment, false, vars_rev, seen)
  end

  defp scan_vars(<<_byte, rest::binary>>, :line_comment, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :line_comment, false, vars_rev, seen)
  end

  defp scan_vars("*/" <> rest, :block_comment, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :normal, false, vars_rev, seen)
  end

  defp scan_vars(<<_c::utf8, rest::binary>>, :block_comment, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :block_comment, false, vars_rev, seen)
  end

  defp scan_vars(<<_byte, rest::binary>>, :block_comment, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :block_comment, false, vars_rev, seen)
  end

  defp scan_vars(<<"\\", _::binary>> = bin, quote_state, _prev_ident?, vars_rev, seen)
       when quote_state in [:single_quote, :double_quote, :back_quote] do
    case PrologLexer.consume_quote_escape(bin) do
      {:ok, _esc_seq, rest} ->
        scan_vars(rest, quote_state, false, vars_rev, seen)

      :nomatch ->
        <<"\\", rest::binary>> = bin
        scan_vars(rest, quote_state, false, vars_rev, seen)
    end
  end

  defp scan_vars("''" <> rest, :single_quote, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :single_quote, false, vars_rev, seen)
  end

  defp scan_vars("'" <> rest, :single_quote, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :normal, false, vars_rev, seen)
  end

  defp scan_vars("\"\"" <> rest, :double_quote, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :double_quote, false, vars_rev, seen)
  end

  defp scan_vars("\"" <> rest, :double_quote, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :normal, false, vars_rev, seen)
  end

  defp scan_vars("``" <> rest, :back_quote, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :back_quote, false, vars_rev, seen)
  end

  defp scan_vars("`" <> rest, :back_quote, _prev_ident?, vars_rev, seen) do
    scan_vars(rest, :normal, false, vars_rev, seen)
  end

  defp scan_vars(<<_c::utf8, rest::binary>>, quote_state, _prev_ident?, vars_rev, seen)
       when quote_state in [:single_quote, :double_quote, :back_quote] do
    scan_vars(rest, quote_state, false, vars_rev, seen)
  end

  defp scan_vars(<<_byte, rest::binary>>, quote_state, _prev_ident?, vars_rev, seen)
       when quote_state in [:single_quote, :double_quote, :back_quote] do
    scan_vars(rest, quote_state, false, vars_rev, seen)
  end

  defp take_ident_chars(<<c::utf8, rest::binary>>, acc) do
    if PrologLexer.ident_char?(c) do
      take_ident_chars(rest, [<<c::utf8>> | acc])
    else
      {acc |> Enum.reverse() |> IO.iodata_to_binary(), <<c::utf8, rest::binary>>}
    end
  end

  defp take_ident_chars(rest, acc) do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  # 不正 UTF-8 バイト列を U+FFFD へ置換し、改行コードを \n へ統一する
  defp normalize_text(binary) do
    binary
    |> ProcessHelper.sanitize_utf8()
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
  end

  defp strip_single_trailing_newline(text) do
    if String.ends_with?(text, "\n") do
      binary_part(text, 0, byte_size(text) - 1)
    else
      text
    end
  end
end
