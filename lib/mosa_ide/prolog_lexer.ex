defmodule MosaIde.PrologLexer do
  @moduledoc """
  `MosaIde.QueryNormalizer`、`MosaIde.TraceParser`、および `MosaIde.CompletionLoader` で
  共通利用する、ISO/IEC 13211-1 準拠の Prolog 字句判定・エスケープ消費ヘルパーです。

  本モジュールはアプリケーション内部利用専用であり、外部向けの公開 API ではありません。
  """

  @doc "mosa がレイアウト空白とみなす Unicode White_Space の判定用ガード。"
  defguard is_layout_char(c)
           when c in 9..13 or c in 0x2000..0x200A or
                  c in [0x20, 0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000]

  @doc """
  コードポイントが Prolog 識別子（英数字・`_`・日本語等の非 ASCII 識別子文字）に
  含まれるかを判定します。

  日本語（かな・漢字等）の識別子直後にある `0'` を文字コード記法と誤認しないため、
  全角空白・句読点・全角記号を除く非 ASCII 文字も識別子構成文字として扱います。
  """
  @spec ident_char?(non_neg_integer()) :: boolean()
  def ident_char?(c)
      when c in ?0..?9 or c in ?A..?Z or c in ?a..?z or c == ?_ do
    true
  end

  def ident_char?(c)
      when c >= 0x80 and not is_layout_char(c) and c not in [0x200B, 0xFEFF] and
             c not in 0x3001..0x303F and c not in 0xFF01..0xFF0F and
             c not in 0xFF1A..0xFF20 and c not in 0xFF3B..0xFF40 and
             c not in 0xFF5B..0xFF65 do
    true
  end

  def ident_char?(_c), do: false

  @doc "変数の先頭に使えるアンダースコア、Unicode 大文字・タイトルケース文字を判定します。"
  @spec var_start_char?(non_neg_integer()) :: boolean()
  def var_start_char?(c) when c < 0x80, do: c in ?A..?Z or c == ?_

  def var_start_char?(c) when c <= 0x10FFFF and c not in 0xD800..0xDFFF,
    do: Regex.match?(~r/[\p{Lu}\p{Lt}]/u, <<c::utf8>>)

  def var_start_char?(_c), do: false

  @doc """
  コードポイントが ISO Prolog の graphic 記号文字集合に含まれるかを判定します。
  """
  @spec graphic_char?(non_neg_integer()) :: boolean()
  def graphic_char?(c)
      when c in [?#, ?$, ?&, ?*, ?+, ?-, ?., ?/, ?:, ?<, ?=, ?>, ??, ?@, ?^, ?~, ?\\] do
    true
  end

  def graphic_char?(_c), do: false

  @doc """
  コードポイントが mosa のレイアウト空白であるかを判定します。
  """
  @spec layout_char?(non_neg_integer()) :: boolean()
  def layout_char?(c), do: is_layout_char(c)

  @doc """
  ピリオド（`.`）の直後が文末ピリオド（full-stop）の条件を満たすかを判定します。

  直後が入力終端、レイアウト空白（全角空白を含む）、行コメント（`%`）、
  またはブロックコメント開始（`/*`）の場合に `true` を返します。
  """
  @spec follows_full_stop?(binary()) :: boolean()
  def follows_full_stop?(""), do: true

  def follows_full_stop?(<<c::utf8, _rest::binary>>)
      when is_layout_char(c),
      do: true

  def follows_full_stop?("%" <> _rest), do: true
  def follows_full_stop?("/*" <> _rest), do: true
  def follows_full_stop?(_other), do: false

  @doc """
  先頭の ISO/IEC 13211-1 16進エスケープ（`\\x<hex>\\`）または
  8進エスケープ（`\\<octal>\\`）を終端バックスラッシュまで一括消費します。

  一致した場合は `{:ok, matched_seq, rest}`、一致しない場合は `:nomatch` を返します。
  """
  @spec consume_iso_numeric_escape(binary()) :: {:ok, binary(), binary()} | :nomatch
  def consume_iso_numeric_escape(<<"\\x", c, rest::binary>>)
      when c in ?0..?9 or c in ?a..?f or c in ?A..?F do
    take_until_closing_backslash(rest, [<<c>>, "\\x"], &hex_digit?/1)
  end

  def consume_iso_numeric_escape(<<"\\", c, rest::binary>>) when c in ?0..?7 do
    take_until_closing_backslash(rest, [<<c>>, "\\"], &octal_digit?/1)
  end

  def consume_iso_numeric_escape(_other), do: :nomatch

  @doc """
  単語境界にある文字コード記法（`0'''`, `0'\\x<hex>\\`, `0'\\<octal>\\`, `0'\\<c>`, `0'<c>`）を
  先頭から 1 トークン分消費します。

  一致した場合は `{:ok, literal, rest}`、一致しない場合は `:nomatch` を返します。
  生の改行（CR / LF）または入力終端が続く `0'` や `0'\\` は文字コード記法として受理しません。
  """
  @spec consume_char_code_literal(binary()) :: {:ok, binary(), binary()} | :nomatch
  def consume_char_code_literal(<<"0'''", rest::binary>>) do
    {:ok, "0'''", rest}
  end

  def consume_char_code_literal(<<"0'\\", rest::binary>>) when byte_size(rest) > 0 do
    case consume_iso_numeric_escape("\\" <> rest) do
      {:ok, esc_seq, after_esc} ->
        {:ok, "0'" <> esc_seq, after_esc}

      :nomatch ->
        case rest do
          <<c, _after_nl::binary>> when c in [?\n, ?\r] ->
            :nomatch

          <<c::utf8, after_char::binary>> ->
            {:ok, <<"0'\\", c::utf8>>, after_char}

          <<byte, after_byte::binary>> ->
            {:ok, <<"0'\\", byte>>, after_byte}
        end
    end
  end

  def consume_char_code_literal(<<"0'", c::utf8, rest::binary>>) when c not in [?\n, ?\r, ?\\] do
    {:ok, <<"0'", c::utf8>>, rest}
  end

  def consume_char_code_literal(_other), do: :nomatch

  @doc """
  単語境界にある基数付き整数リテラル（`<2..36>'<digits>`）を先頭から 1 トークン分消費します。

  一致した場合は `{:ok, literal, rest}`、一致しない場合は `:nomatch` を返します。
  """
  @spec consume_radix_integer_literal(binary()) :: {:ok, binary(), binary()} | :nomatch
  def consume_radix_integer_literal(bin) when is_binary(bin) do
    case parse_radix_integer_literal(bin) do
      {:ok, literal, _value, rest} -> {:ok, literal, rest}
      :nomatch -> :nomatch
    end
  end

  @doc """
  単語境界にある基数付き整数リテラル（`<2..36>'<digits>`）を先頭から解析し、
  リテラル文字列・整数値・残りバイナリを返します。

  一致した場合は `{:ok, literal, value, rest}`、一致しない場合は `:nomatch` を返します。
  """
  @spec parse_radix_integer_literal(binary()) ::
          {:ok, binary(), non_neg_integer(), binary()} | :nomatch
  def parse_radix_integer_literal(<<c, _rest::binary>> = bin) when c in ?0..?9 do
    case take_radix_base(bin, 0, []) do
      {:ok, base, base_digits, rest_after_quote} when base in 2..36 ->
        case take_radix_digits(rest_after_quote, base, []) do
          {"", _rest} ->
            :nomatch

          {radix_str, rest_after_radix} ->
            literal = base_digits <> "'" <> radix_str
            {:ok, literal, String.to_integer(radix_str, base), rest_after_radix}
        end

      _other ->
        :nomatch
    end
  end

  def parse_radix_integer_literal(_other), do: :nomatch

  @doc """
  クォート文字列（`'...'` / `"..."` / `` `...` ``）内のバックスラッシュエスケープを
  先頭から 1 シーケンス分消費します。

  ISO 16進／8進エスケープ（`\\x<hex>\\` / `\\<octal>\\`）を優先的に終端 `\\` まで消費し、
  それ以外は `\\\\`・継続行 `\\\\\\n`・一般の `\\<char>` を消費します。
  先頭が `\\` でない場合や末尾単独の `\\` の場合は `:nomatch` を返します。
  """
  @spec consume_quote_escape(binary()) :: {:ok, binary(), binary()} | :nomatch
  def consume_quote_escape(<<"\\", rest::binary>> = bin) when byte_size(rest) > 0 do
    case consume_iso_numeric_escape(bin) do
      {:ok, esc_seq, after_esc} ->
        {:ok, esc_seq, after_esc}

      :nomatch ->
        case rest do
          <<c::utf8, after_char::binary>> ->
            {:ok, <<"\\", c::utf8>>, after_char}

          <<byte, after_byte::binary>> ->
            {:ok, <<"\\", byte>>, after_byte}
        end
    end
  end

  def consume_quote_escape(_other), do: :nomatch

  defp take_until_closing_backslash(<<"\\", rest::binary>>, acc, _digit_pred) do
    {:ok, ["\\" | acc] |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp take_until_closing_backslash(<<c, rest::binary>>, acc, digit_pred) do
    if digit_pred.(c) do
      take_until_closing_backslash(rest, [<<c>> | acc], digit_pred)
    else
      :nomatch
    end
  end

  defp take_until_closing_backslash("", _acc, _digit_pred), do: :nomatch

  defp hex_digit?(c) when c in ?0..?9 or c in ?a..?f or c in ?A..?F, do: true
  defp hex_digit?(_c), do: false

  defp octal_digit?(c) when c in ?0..?7, do: true
  defp octal_digit?(_c), do: false

  defp take_radix_base(<<c, rest::binary>>, base, acc) when c in ?0..?9 do
    next_base = base * 10 + (c - ?0)

    if next_base > 36 do
      :nomatch
    else
      take_radix_base(rest, next_base, [<<c>> | acc])
    end
  end

  defp take_radix_base(<<"'", rest::binary>>, base, acc) when base in 2..36 do
    {:ok, base, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp take_radix_base(_other, _base, _acc), do: :nomatch

  defp take_radix_digits(<<c, rest::binary>> = bin, base, acc) do
    case radix_digit_value(c) do
      val when is_integer(val) and val < base ->
        take_radix_digits(rest, base, [<<c>> | acc])

      _other ->
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}
    end
  end

  defp take_radix_digits("", _base, acc) do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), ""}
  end

  defp radix_digit_value(c) when c in ?0..?9, do: c - ?0
  defp radix_digit_value(c) when c in ?a..?z, do: c - ?a + 10
  defp radix_digit_value(c) when c in ?A..?Z, do: c - ?A + 10
  defp radix_digit_value(_c), do: nil
end
