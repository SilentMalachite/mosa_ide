defmodule MosaIde.PrologLexerTest do
  use ExUnit.Case, async: true

  alias MosaIde.PrologLexer

  test "var_start_char?/1 は大文字・タイトルケース・アンダースコアだけを受け入れる" do
    for ch <- [?A, ?_, ?Γ, ?Ａ, ?Ä, ?ǅ, ?𐐀], do: assert(PrologLexer.var_start_char?(ch))
    for ch <- [?a, ?γ, ?ä, ?親, ?0, ?！, 0xD800], do: refute(PrologLexer.var_start_char?(ch))
  end

  describe "ident_char?/1 と graphic_char?/1" do
    test "ASCII・日本語識別子文字と区切り文字・全角記号を正しく識別する" do
      for ch <- [?a, ?z, ?A, ?Z, ?0, ?9, ?_, ?あ, ?漢, ?カ] do
        assert PrologLexer.ident_char?(ch)
      end

      for ch <- [?\s, ?\t, ?\n, ?., ?(, ?), ?', 0x3000, ?、, ?。, ?（, ?）] do
        refute PrologLexer.ident_char?(ch)
      end
    end

    test "ISO Prolog の graphic 記号文字集合のみ true を返す" do
      for ch <- [?#, ?$, ?&, ?*, ?+, ?-, ?., ?/, ?:, ?<, ?=, ?>, ??, ?@, ?^, ?~, ?\\] do
        assert PrologLexer.graphic_char?(ch)
      end

      for ch <- [?a, ?0, ?_, ?(, ?), ?,, ?;, ?\s, ?'] do
        refute PrologLexer.graphic_char?(ch)
      end
    end
  end

  describe "consume_iso_numeric_escape/1" do
    test "16進・8進エスケープを終端バックスラッシュまで消費し、未閉じ・不正桁は :nomatch を返す" do
      assert {:ok, "\\x41\\", "'"} == PrologLexer.consume_iso_numeric_escape("\\x41\\'")
      assert {:ok, "\\x0\\", "rest"} == PrologLexer.consume_iso_numeric_escape("\\x0\\rest")
      assert {:ok, "\\x3042\\", ""} == PrologLexer.consume_iso_numeric_escape("\\x3042\\")
      assert {:ok, "\\101\\", "'"} == PrologLexer.consume_iso_numeric_escape("\\101\\'")
      assert {:ok, "\\0\\", ""} == PrologLexer.consume_iso_numeric_escape("\\0\\")

      # 桁なし・未閉じ・非進数文字・改行混入・非バックスラッシュ開始は :nomatch
      assert :nomatch == PrologLexer.consume_iso_numeric_escape("\\x\\")
      assert :nomatch == PrologLexer.consume_iso_numeric_escape("\\x41'")
      assert :nomatch == PrologLexer.consume_iso_numeric_escape("\\x41\n\\")
      assert :nomatch == PrologLexer.consume_iso_numeric_escape("\\xGG\\")
      assert :nomatch == PrologLexer.consume_iso_numeric_escape("\\8\\")
      assert :nomatch == PrologLexer.consume_iso_numeric_escape("\\101")
      assert :nomatch == PrologLexer.consume_iso_numeric_escape("\\\\")
      assert :nomatch == PrologLexer.consume_iso_numeric_escape("\\'")
      assert :nomatch == PrologLexer.consume_iso_numeric_escape("abc")
    end
  end

  describe "consume_char_code_literal/1" do
    test "0''', 0'\\x<hex>\\, 0'\\<octal>\\, 0'\\<c>, 0'<c> を正しく消費し、生改行や非該当は :nomatch を返す" do
      assert {:ok, "0'''", "."} == PrologLexer.consume_char_code_literal("0'''.")
      assert {:ok, "0'\\x41\\", "."} == PrologLexer.consume_char_code_literal("0'\\x41\\.")
      assert {:ok, "0'\\101\\", ", X"} == PrologLexer.consume_char_code_literal("0'\\101\\, X")
      assert {:ok, "0'\\'", "."} == PrologLexer.consume_char_code_literal("0'\\'.")
      assert {:ok, "0'\\\\", "."} == PrologLexer.consume_char_code_literal("0'\\\\.")
      assert {:ok, "0'\\n", "."} == PrologLexer.consume_char_code_literal("0'\\n.")
      assert {:ok, "0'a", "."} == PrologLexer.consume_char_code_literal("0'a.")
      assert {:ok, "0'%", "."} == PrologLexer.consume_char_code_literal("0'%.")
      assert {:ok, "0'あ", "."} == PrologLexer.consume_char_code_literal("0'あ.")
      assert :nomatch == PrologLexer.consume_char_code_literal("0'\\")

      # 不正 UTF-8 バイトを含む 0'\ 形式もクラッシュせず 1 バイト消費する
      assert {:ok, <<"0'\\", 0xFF>>, "x"} ==
               PrologLexer.consume_char_code_literal(<<"0'\\", 0xFF, "x">>)

      assert :nomatch == PrologLexer.consume_char_code_literal("0'\n")
      assert :nomatch == PrologLexer.consume_char_code_literal("0'\r")
      assert :nomatch == PrologLexer.consume_char_code_literal("0'\\\n")
      assert :nomatch == PrologLexer.consume_char_code_literal("0'\\\na.")
      assert :nomatch == PrologLexer.consume_char_code_literal("0'\\\r\n")
      assert :nomatch == PrologLexer.consume_char_code_literal("0'")
      assert :nomatch == PrologLexer.consume_char_code_literal("1'a")
      assert :nomatch == PrologLexer.consume_char_code_literal("")
    end
  end

  describe "consume_quote_escape/1" do
    test "クォート内の ISO 数値エスケープ・一般エスケープ・継続行エスケープを消費する" do
      assert {:ok, "\\x27\\", "'"} == PrologLexer.consume_quote_escape("\\x27\\'")
      assert {:ok, "\\x41\\", "\\'"} == PrologLexer.consume_quote_escape("\\x41\\\\'")
      assert {:ok, "\\101\\", "'"} == PrologLexer.consume_quote_escape("\\101\\'")
      assert {:ok, "\\\\", "'"} == PrologLexer.consume_quote_escape("\\\\'")
      assert {:ok, "\\'", "rest"} == PrologLexer.consume_quote_escape("\\'rest")
      assert {:ok, "\\\n", "next"} == PrologLexer.consume_quote_escape("\\\nnext")
      assert {:ok, "\\x", "41'"} == PrologLexer.consume_quote_escape("\\x41'")
      assert {:ok, "\\0", "rest"} == PrologLexer.consume_quote_escape("\\0rest")

      # 不正 UTF-8 バイトの直前バックスラッシュでもクラッシュしない
      assert {:ok, <<"\\", 0xFF>>, "x"} == PrologLexer.consume_quote_escape(<<"\\", 0xFF, "x">>)

      # 単独の末尾バックスラッシュや通常文字は :nomatch
      assert :nomatch == PrologLexer.consume_quote_escape("\\")
      assert :nomatch == PrologLexer.consume_quote_escape("abc")
      assert :nomatch == PrologLexer.consume_quote_escape("")
    end
  end
end
