defmodule MosaIde.QueryNormalizerTest do
  use ExUnit.Case, async: true

  alias MosaIde.PrologLexer
  alias MosaIde.QueryNormalizer

  describe "基本クエリの正規化" do
    test "ピリオドの有無・前後空白・CRLF 単一行化・UTF-8 日本語アトム・不正バイト拒否を正しく正規化する" do
      assert {:ok, "X = hello."} = QueryNormalizer.normalize("X = hello.")
      assert {:ok, "X = hello."} = QueryNormalizer.normalize("  X = hello  ")
      assert {:ok, "X = 1, Y = 2."} = QueryNormalizer.normalize("X = 1,\r\n  Y = 2")
      assert {:ok, "X = こんにちは."} = QueryNormalizer.normalize("X = こんにちは")
      assert {:error, :empty_query} = QueryNormalizer.normalize("")
      assert {:error, :empty_query} = QueryNormalizer.normalize("   \n\t\r\n  ")
      assert {:error, :invalid_utf8} = QueryNormalizer.normalize(<<"X = ", 0xFF, ".">>)
      assert {:error, :invalid_query} = QueryNormalizer.normalize("X = 'a\0b'.")
    end
  end

  describe "行末コメントおよびブロックコメントの除去" do
    test "クォート外の % 行末コメントを除去し、必要に応じてピリオドを補完する" do
      assert {:ok, "X = hello."} = QueryNormalizer.normalize("X = hello % 行末コメント")
      assert {:ok, "X = hello."} = QueryNormalizer.normalize("X = hello. % 同一行コメント")

      multiline = "% 先頭コメント\nX = 1,\n% 途中コメント\nY = 2.\n% 末尾コメント"
      assert {:ok, "X = 1, Y = 2."} = QueryNormalizer.normalize(multiline)

      assert {:error, :empty_query} = QueryNormalizer.normalize("% コメントのみ\n  % 2行目")
    end

    test "ブロックコメントを除去し、未閉じの場合は {:error, :unterminated_comment} を返す" do
      assert {:ok, "X = hello."} =
               QueryNormalizer.normalize("/* 先頭 */ X = hello /* 末尾 */")

      multiline_block = "X = 1,\n/* 複数行の\nブロックコメント */\nY = 2"
      assert {:ok, "X = 1, Y = 2."} = QueryNormalizer.normalize(multiline_block)

      assert {:error, :empty_query} = QueryNormalizer.normalize("/* コメントのみ\n2行目 */")
      assert {:error, :unterminated_comment} = QueryNormalizer.normalize("X = 1 /* 未閉じ")
    end
  end

  describe "クォート保護・改行検出・未閉じ検出" do
    test "シングル・ダブル・バッククォート内の % や /* およびエスケープを保持する" do
      assert {:ok, "X = '% keep /* */ \\' '' \\\\'."} =
               QueryNormalizer.normalize("X = '% keep /* */ \\' '' \\\\'")

      assert {:ok, "X = \"% keep /* */ \\\" \"\" \\\\\"."} =
               QueryNormalizer.normalize("X = \"% keep /* */ \\\" \"\" \\\\\"")

      assert {:ok, "X = `% keep /* */ \\` `` \\\\`."} =
               QueryNormalizer.normalize("X = `% keep /* */ \\` `` \\\\`")
    end

    test "ISO 16進／8進エスケープ（\\x<hex>\\ / \\<octal>\\）で終わるクォートを未閉じと誤認しない" do
      assert {:ok, "X = '\\x41\\'."} = QueryNormalizer.normalize("X = '\\x41\\'.")
      assert {:ok, "X = '\\x27\\'."} = QueryNormalizer.normalize("X = '\\x27\\'")
      assert {:ok, "X = '\\x0\\', Y = 1."} = QueryNormalizer.normalize("X = '\\x0\\', Y = 1")
      assert {:ok, "X = '\\101\\'."} = QueryNormalizer.normalize("X = '\\101\\'.")
      assert {:ok, "X = '\\0\\'."} = QueryNormalizer.normalize("X = '\\0\\'")
      assert {:ok, "X = \"\\x41\\\"."} = QueryNormalizer.normalize("X = \"\\x41\\\"")
      assert {:ok, "X = `\\101\\`."} = QueryNormalizer.normalize("X = `\\101\\`")
      assert {:ok, "X = '\\x41\\\\\\'."} = QueryNormalizer.normalize("X = '\\x41\\\\\\'.")

      # 終端 \ の直後に未閉じの \' が続く場合は正しく未閉じクォートとして検出する
      assert {:error, :unterminated_quote} = QueryNormalizer.normalize("X = '\\x41\\\\'.")
      assert {:error, :unterminated_quote} = QueryNormalizer.normalize("X = '\\101\\\\'.")

      # エスケープ途中に生改行が含まれる場合は :newline_in_quote として拒否する
      assert {:error, :newline_in_quote} = QueryNormalizer.normalize("X = '\\x41\n\\'.")
    end

    test "閉じていないクォートを送信前に {:error, :unterminated_quote} として検出する" do
      assert {:error, :unterminated_quote} = QueryNormalizer.normalize("X = 'abc")
      assert {:error, :unterminated_quote} = QueryNormalizer.normalize("X = \"abc")
      assert {:error, :unterminated_quote} = QueryNormalizer.normalize("X = `abc")
      assert {:error, :unterminated_quote} = QueryNormalizer.normalize("X = 'abc\\'")
    end

    test "クォート内の生改行を {:error, :newline_in_quote} として拒否し、継続行エスケープとクォート外空行を正しく扱う" do
      assert {:error, :newline_in_quote} = QueryNormalizer.normalize("X = 'a\nb'.")
      assert {:error, :newline_in_quote} = QueryNormalizer.normalize("X = 'a\n\nb'.")
      assert {:error, :newline_in_quote} = QueryNormalizer.normalize("X = \"a\nb\".")
      assert {:error, :newline_in_quote} = QueryNormalizer.normalize("X = `a\nb`.")
      assert {:error, :newline_in_quote} = QueryNormalizer.normalize("X = 'a\\\\\nb'.")

      # バックスラッシュによる継続行エスケープは ISO 規則に従い畳み込んで単一行化する
      assert {:ok, "X = 'ab'."} = QueryNormalizer.normalize("X = 'a\\\nb'")
      assert {:ok, "X = \"ab\"."} = QueryNormalizer.normalize("X = \"a\\\nb\"")
      assert {:ok, "X = `ab`."} = QueryNormalizer.normalize("X = `a\\\nb`")

      # 0'\\\n は文字コード記法として受理せず、未閉じクォートとして送信前に拒否する
      assert {:error, :unterminated_quote} =
               QueryNormalizer.normalize("X = 0'\\\nY = injected.")

      # クォート外の空行・改行は除去して単一行へ連結する
      assert {:ok, "X = 1, Y = 2."} =
               QueryNormalizer.normalize("\n% lead\n\nX = 1,\n\nY = 2.\n\n")

      # 1 行目に構文エラーを含む複数行クエリも改行を含まない単一行に正規化する
      assert {:ok, normalized_err} = QueryNormalizer.normalize("X = (1 + ),\nY = injected.")
      assert normalized_err == "X = (1 + ), Y = injected."
      refute String.contains?(normalized_err, "\n")
    end
  end

  describe "文字コード記法 0'・日本語識別子・graphic 記号末尾の境界ケース" do
    test "未完の文字コードエスケープが補完ピリオドを消費しないよう送信前に拒否する" do
      assert {:error, :unterminated_quote} = QueryNormalizer.normalize("X is 0'\\")
      assert {:ok, "X is 0'\\.."} = QueryNormalizer.normalize("X is 0'\\.")
    end

    test "行末の文字コード記法に含まれる空白を保持し、後続の空白とコメントだけを除去する" do
      for space <- [" ", "\u3000", "\u00A0"] do
        query = "X is 0'" <> space

        for suffix <- ["", ".", " % space", "% space\r\n", "  /* space */  "] do
          assert QueryNormalizer.normalize(query <> suffix) == {:ok, query <> "."}
        end
      end

      assert {:ok, "X is 0'　 + 1."} = QueryNormalizer.normalize("X is 0'　% 全角空白\n  + 1")
      assert {:error, :multiple_goals} = QueryNormalizer.normalize("X is 0' . Y = 1.")
      assert {:error, :unterminated_quote} = QueryNormalizer.normalize("X is 0'")
    end

    test "0''', 0'\\', 0'\\\\, 0'%, 0'. を正しく扱い、英数字および日本語識別子末尾の 0' を誤認しない" do
      assert {:ok, "X is 0'''."} = QueryNormalizer.normalize("X is 0'''")
      assert {:ok, "X is 0'''."} = QueryNormalizer.normalize("X is 0'''.")
      assert {:ok, "X is 0'\\'."} = QueryNormalizer.normalize("X is 0'\\'")
      assert {:ok, "X is 0'\\\\."} = QueryNormalizer.normalize("X is 0'\\\\")
      assert {:ok, "X is 0'%."} = QueryNormalizer.normalize("X is 0'%")
      assert {:ok, "X is 0'.."} = QueryNormalizer.normalize("X is 0'.")
      assert {:ok, "X is 0'.."} = QueryNormalizer.normalize("X is 0'..")
      assert {:ok, "X = 0'\\x41\\."} = QueryNormalizer.normalize("X = 0'\\x41\\")
      assert {:ok, "X = 0'\\x41\\."} = QueryNormalizer.normalize("X = 0'\\x41\\.")
      assert {:ok, "X = 0'\\101\\."} = QueryNormalizer.normalize("X = 0'\\101\\")
      assert {:ok, "X = 0'\\101\\."} = QueryNormalizer.normalize("X = 0'\\101\\.")
      assert {:error, :multiple_goals} = QueryNormalizer.normalize("X = 0'\\x41\\. Y = 1.")

      # 10 や日本語識別子の末尾の 0 と続く 'abc%' を文字コード記法と誤認しないこと
      assert {:ok, "X = 10'abc%'."} = QueryNormalizer.normalize("X = 10'abc%'")
      assert {:ok, "X = ぷろろぐ0, Y = 'abc'."} = QueryNormalizer.normalize("X = ぷろろぐ0, Y = 'abc'")
      assert {:ok, "X = あ0'abc%'."} = QueryNormalizer.normalize("X = あ0'abc%' ")

      # 全角括弧など非識別子直後の 0' は文字コード記法として扱うこと
      assert {:ok, "X = （0'a）."} = QueryNormalizer.normalize("X = （0'a）")
      assert {:ok, "X = （0'%）."} = QueryNormalizer.normalize("X = （0'%）")
    end

    test "末尾が graphic 記号トークンの場合は空白を挟んでピリオド補完し、二重補完しない" do
      assert {:ok, "X = + ."} = QueryNormalizer.normalize("X = +")
      assert {:ok, "X = +. ."} = QueryNormalizer.normalize("X = +.")
      assert {:ok, "X = +. ."} = QueryNormalizer.normalize("X = +.   % コメント")
      assert {:ok, "X = +. ."} = QueryNormalizer.normalize("X = +. .")
      assert {:ok, "X = .+ ."} = QueryNormalizer.normalize("X = .+")
    end

    test "クォートされたピリオドや小数・単独ピリオドの末尾判定を正しく行う" do
      assert {:ok, "X = '.'."} = QueryNormalizer.normalize("X = '.'")
      assert {:ok, "X = 1.5."} = QueryNormalizer.normalize("X = 1.5")
      assert {:ok, "X = 1.5."} = QueryNormalizer.normalize("X = 1.5.")
      assert {:ok, "X = ."} = QueryNormalizer.normalize("X = .")
    end
  end

  describe "複数ゴールの検出と非文末ピリオドの識別" do
    test "mosa が空白として扱う文字の前で文末を認識し、引用内の空白は保持する" do
      spaces =
        [?\v, ?\f, 0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F] ++
          Enum.to_list(0x2000..0x200A)

      for cp <- spaces do
        space = <<cp::utf8>>
        assert QueryNormalizer.normalize("X=1." <> space <> "Y=2.") == {:error, :multiple_goals}
        assert QueryNormalizer.normalize("X=1." <> space) == {:ok, "X=1."}
        assert QueryNormalizer.normalize(space) == {:error, :empty_query}
        assert QueryNormalizer.normalize("X=0'" <> space) == {:ok, "X=0'" <> space <> "."}
        assert QueryNormalizer.normalize("X='#{space}'") == {:ok, "X='#{space}'."}
      end
    end

    test "文末ピリオドの後に 2 つ目のゴールが続く場合は {:error, :multiple_goals} を返す" do
      assert {:error, :multiple_goals} = QueryNormalizer.normalize("X = 1. Y = 2.")
      assert {:error, :multiple_goals} = QueryNormalizer.normalize("X = 1 ; X = 2. Y = 3.")
      assert {:error, :multiple_goals} = QueryNormalizer.normalize("X = 1.\nY = 2")
      assert {:error, :multiple_goals} = QueryNormalizer.normalize("X = 1.% コメント\nY = 2.")
      assert {:error, :multiple_goals} = QueryNormalizer.normalize("X = 1./* コメント */Y = 2.")
    end

    test "小数・ドット関手・クォート内ピリオド・0'.・末尾コメントは単一ゴールとして扱う" do
      assert {:ok, "X is 1.5 + 2.5."} = QueryNormalizer.normalize("X is 1.5 + 2.5")
      assert {:ok, "X is 1.5 + 2.5."} = QueryNormalizer.normalize("X is 1.5 + 2.5.")
      assert {:ok, "X = .(1, [2])."} = QueryNormalizer.normalize("X = .(1, [2])")
      assert {:ok, "X = .(1, [2])."} = QueryNormalizer.normalize("X = .(1, [2]).")

      assert {:ok, "X = 'a. b', Y = \"c. d\"."} =
               QueryNormalizer.normalize("X = 'a. b', Y = \"c. d\".")

      assert {:ok, "X is 0'., Y = 1."} = QueryNormalizer.normalize("X is 0'., Y = 1")
      assert {:ok, "X = (+.), Y = (.+)."} = QueryNormalizer.normalize("X = (+.), Y = (.+)")
      assert {:ok, "X = 1."} = QueryNormalizer.normalize("X = 1.   % trailing\n/* block */\n  ")
    end
  end

  describe "基数付き整数リテラル（<2..36>'<digits>）と全角空白の境界ケース" do
    test "2..36 進数の基数付き整数リテラルを未閉じクォートと誤認せず正規化する" do
      assert {:ok, "X is 16'ff."} = QueryNormalizer.normalize("X is 16'ff")
      assert {:ok, "X is 16'FF."} = QueryNormalizer.normalize("X is 16'FF.")
      assert {:ok, "X is 2'1010."} = QueryNormalizer.normalize("X is 2'1010.")
      assert {:ok, "X is 8'77 + 36'zZ."} = QueryNormalizer.normalize("X is 8'77 + 36'zZ")
      assert {:ok, "X is 16'ff+2'1010."} = QueryNormalizer.normalize("X is 16'ff+2'1010")
      assert {:ok, "X is 02'10."} = QueryNormalizer.normalize("X is 02'10")
      assert {:ok, "X is 10'123."} = QueryNormalizer.normalize("X is 10'123")
      assert {:ok, "X is 16'ff."} = QueryNormalizer.normalize("X is 16'ff % 行末コメント")
      assert {:ok, "X is 16'ff."} = QueryNormalizer.normalize("　X is 16'ff.　")
      assert {:error, :multiple_goals} = QueryNormalizer.normalize("X is 16'ff. Y = 1.")
    end

    test "基数範囲外・無効桁・識別子末尾の数字＋クォートを誤って基数リテラルとみなさない" do
      # 基数 10 に対して 'a' は無効桁のため通常アトムとして扱われる
      assert {:ok, "X = 10'abc%'."} = QueryNormalizer.normalize("X = 10'abc%'")
      # 識別子末尾や基数範囲外（1 / 37 / 916）では通常クォートとして扱う
      assert {:ok, "X = foo16'abc%'."} = QueryNormalizer.normalize("X = foo16'abc%'")
      assert {:ok, "X = 1'0'."} = QueryNormalizer.normalize("X = 1'0'")
      assert {:ok, "X = 37'a'."} = QueryNormalizer.normalize("X = 37'a'")
      assert {:ok, "X = 916'ff'."} = QueryNormalizer.normalize("X = 916'ff'")

      # 基数 16 に対して 'g' は無効桁なので未閉じシングルクォートとして拒否される
      assert {:error, :unterminated_quote} = QueryNormalizer.normalize("X is 16'gg")
      assert {:error, :unterminated_quote} = QueryNormalizer.normalize("X is 16'")
    end

    test "PrologLexer の基数リテラル解析・レイアウト空白・文末ピリオド判定が期待通り動作する" do
      assert {:ok, "16'ff", 255, "+1"} = PrologLexer.parse_radix_integer_literal("16'ff+1")
      assert {:ok, "2'1010", 10, "."} = PrologLexer.parse_radix_integer_literal("2'1010.")
      assert {:ok, "36'zZ", 1295, ""} = PrologLexer.parse_radix_integer_literal("36'zZ")
      assert :nomatch = PrologLexer.parse_radix_integer_literal("0'a")
      assert :nomatch = PrologLexer.parse_radix_integer_literal("1'0")
      assert :nomatch = PrologLexer.parse_radix_integer_literal("37'1")
      assert :nomatch = PrologLexer.parse_radix_integer_literal("10'abc")

      assert PrologLexer.layout_char?(?\s)
      assert PrologLexer.layout_char?(?\t)
      assert PrologLexer.layout_char?(?\n)
      assert PrologLexer.layout_char?(?\r)
      assert PrologLexer.layout_char?(0x3000)
      refute PrologLexer.layout_char?(?a)

      assert PrologLexer.follows_full_stop?("")
      assert PrologLexer.follows_full_stop?(" ")
      assert PrologLexer.follows_full_stop?("\u3000")
      assert PrologLexer.follows_full_stop?("% comment")
      assert PrologLexer.follows_full_stop?("/* comment */")
      refute PrologLexer.follows_full_stop?("5")
    end
  end
end
