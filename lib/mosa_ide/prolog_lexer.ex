defmodule MosaIde.PrologLexer do
  @moduledoc """
  `MosaIde.QueryNormalizer` および `MosaIde.TraceParser` で共通利用する、
  ISO/IEC 13211-1 準拠の Prolog 字句判定・エスケープ消費ヘルパーです。

  本モジュールはアプリケーション内部利用専用であり、外部向けの公開 API ではありません。
  """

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
      when c >= 0x80 and c not in [0x00A0, 0x3000, 0xFEFF] and
             c not in 0x2000..0x200B and c not in 0x2028..0x2029 and
             c not in 0x3001..0x303F and c not in 0xFF01..0xFF0F and
             c not in 0xFF1A..0xFF20 and c not in 0xFF3B..0xFF40 and
             c not in 0xFF5B..0xFF65 do
    true
  end

  def ident_char?(_c), do: false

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
  生の改行（CR / LF）が続く `0'` または `0'\\` は文字コード記法として受理しません。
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

  def consume_char_code_literal(<<"0'", c::utf8, rest::binary>>) when c not in [?\n, ?\r] do
    {:ok, <<"0'", c::utf8>>, rest}
  end

  def consume_char_code_literal(_other), do: :nomatch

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
end
