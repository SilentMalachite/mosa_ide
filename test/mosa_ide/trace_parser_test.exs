defmodule MosaIde.TraceParserTest do
  use ExUnit.Case, async: true

  alias MosaIde.TraceParser

  describe "parse_port_line/1" do
    test "日本語ロケールの全 5 ポートを停止あり（\" ? \" / \" ?\"）でパースできる" do
      cases = [
        {" 呼出: (1) len([a],_G1) ? ", :call, 1, "len([a],_G1)"},
        {" 成功: (2) len([],0) ? ", :exit, 2, "len([],0)"},
        {" 再試行: (1) c(_G1) ? ", :redo, 1, "c(_G1)"},
        {" 失敗: (3) 1>1 ? ", :fail, 3, "1>1"},
        {" 例外: (1) bad oops ?", :exception, 1, "bad oops"}
      ]

      for {line, expected_port, expected_depth, expected_goal} <- cases do
        assert {:ok, entry} = TraceParser.parse_port_line(line)
        assert entry.port == expected_port
        assert entry.depth == expected_depth
        assert entry.goal == expected_goal
        assert entry.leashed? == true
        assert entry.raw == line
      end
    end

    test "英語ロケールの全 5 ポートを停止あり・停止なしの両方でパースできる" do
      leashed_cases = [
        {" Call: (1) len([a],_G1) ? ", :call, 1, "len([a],_G1)"},
        {" Exit: (2) len([],0) ?", :exit, 2, "len([],0)"},
        {" Redo: (1) c(_G1) ? ", :redo, 1, "c(_G1)"},
        {" Fail: (1) 1>1 ? ", :fail, 1, "1>1"},
        {" Exception: (1) bad oops ? ", :exception, 1, "bad oops"}
      ]

      for {line, expected_port, expected_depth, expected_goal} <- leashed_cases do
        assert {:ok, entry} = TraceParser.parse_port_line(line)
        assert entry.port == expected_port
        assert entry.depth == expected_depth
        assert entry.goal == expected_goal
        assert entry.leashed? == true
      end

      unleashed_cases = [
        {" Call: (1) c(_G1)", :call, 1, "c(_G1)"},
        {" Exit: (1) c(1)", :exit, 1, "c(1)"},
        {" Redo: (12) member(_G1,[1,2])", :redo, 12, "member(_G1,[1,2])"},
        {" Fail: (2) 1>1", :fail, 2, "1>1"},
        {" Exception: (1) bad oops", :exception, 1, "bad oops"}
      ]

      for {line, expected_port, expected_depth, expected_goal} <- unleashed_cases do
        assert {:ok, entry} = TraceParser.parse_port_line(line)
        assert entry.port == expected_port
        assert entry.depth == expected_depth
        assert entry.goal == expected_goal
        assert entry.leashed? == false
      end
    end

    test "日本語述語・演算子・空白を含む例外ポートをパースできる" do
      assert {:ok, ja_entry} = TraceParser.parse_port_line(" 呼出: (1) 親(花子,太郎) ? ")
      assert ja_entry.port == :call
      assert ja_entry.depth == 1
      assert ja_entry.goal == "親(花子,太郎)"

      assert {:ok, op_entry} = TraceParser.parse_port_line(" 呼出: (2) _G1 is 0+1 ? ")
      assert op_entry.goal == "_G1 is 0+1"

      assert {:ok, exc_entry} =
               TraceParser.parse_port_line(
                 " 例外: (1) _G1 is 1+a error(type_error(evaluable,a/0),context((is)/2,_G2)) ? "
               )

      assert exc_entry.port == :exception

      assert exc_entry.goal ==
               "_G1 is 1+a error(type_error(evaluable,a/0),context((is)/2,_G2))"
    end

    test "末尾に '?' を含む例外項でも停止マーカー ' ? ' を優先して剥がす" do
      assert {:ok, entry} = TraceParser.parse_port_line(" 例外: (1) bad ? ? ")
      assert entry.port == :exception
      assert entry.goal == "bad ?"
      assert entry.leashed? == true
      assert entry.raw == " 例外: (1) bad ? ? "
    end

    test "CRLF と不正 UTF-8 バイト列を安全に正規化してパースできる" do
      assert {:ok, crlf_entry} = TraceParser.parse_port_line(" Call: (1) foo(bar) ? \r\n")
      assert crlf_entry.goal == "foo(bar)"
      assert crlf_entry.leashed? == true
      assert crlf_entry.raw == " Call: (1) foo(bar) ? "

      bad_utf8 = <<" 呼出: (1) atom(", 0xFF, 0xFE, ") ? ">>
      assert {:ok, utf8_entry} = TraceParser.parse_port_line(bad_utf8)
      assert String.valid?(utf8_entry.goal)
      assert utf8_entry.goal == "atom(\uFFFD)"
    end

    test "不正な形式・0以下の深さ・空ゴール・複数行を :nomatch として拒否する" do
      assert TraceParser.parse_port_line("呼出: (1) foo ? ") == :nomatch
      assert TraceParser.parse_port_line("Call: (1) foo ? ") == :nomatch
      assert TraceParser.parse_port_line(" Call: (0) foo ? ") == :nomatch
      assert TraceParser.parse_port_line(" Call: (-1) foo ? ") == :nomatch
      assert TraceParser.parse_port_line(" Call: (abc) foo ? ") == :nomatch
      assert TraceParser.parse_port_line(" Call: (1)  ? ") == :nomatch
      assert TraceParser.parse_port_line(" Call: (1)    ") == :nomatch
      assert TraceParser.parse_port_line(" Unknown: (1) foo ? ") == :nomatch
      assert TraceParser.parse_port_line(" Call: (1) foo ? \n Call: (2) bar ? ") == :nomatch
      assert TraceParser.parse_port_line(" Call: (1) foo ? \n\n") == :nomatch
      assert TraceParser.parse_port_line("") == :nomatch
    end
  end

  describe "split_inline_port/1" do
    test "純粋なポート行では前置文字列を空として返す" do
      assert {:ok, "", entry} = TraceParser.split_inline_port(" 呼出: (1) c(_G1) ? ")
      assert entry.port == :call
      assert entry.depth == 1
      assert entry.goal == "c(_G1)"
      assert entry.leashed? == true
    end

    test "改行なし write/1 出力が前置された行を出力とポートエントリに分離できる" do
      assert {:ok, "hi", entry1} = TraceParser.split_inline_port("hi 成功: (2) write(hi) ? ")
      assert entry1.port == :exit
      assert entry1.depth == 2
      assert entry1.goal == "write(hi)"
      assert entry1.leashed? == true

      assert {:ok, "hello world", entry2} =
               TraceParser.split_inline_port("hello world 成功: (1) write('hello world') ? ")

      assert entry2.port == :exit
      assert entry2.depth == 1
      assert entry2.goal == "write('hello world')"
      assert entry2.leashed? == true
    end

    test "前置テキストに不対シングルクォートが含まれていても正しく分離できる" do
      assert {:ok, "it's", entry} =
               TraceParser.split_inline_port("it's 成功: (1) write('it\\'s') ? ")

      assert entry.port == :exit
      assert entry.goal == "write('it\\'s')"
      assert entry.leashed? == true
    end

    test "ゴール内のシングルクォートで保護された偽ポート文字列に誤爆しない" do
      assert {:ok, "", entry1} =
               TraceParser.split_inline_port(" Call: (1) write(' Call: (1) x') ? ")

      assert entry1.port == :call
      assert entry1.goal == "write(' Call: (1) x')"

      assert {:ok, " Call: (1) fake", entry2} =
               TraceParser.split_inline_port(
                 " Call: (1) fake 成功: (1) write(' Call: (1) fake') ? "
               )

      assert entry2.port == :exit
      assert entry2.goal == "write(' Call: (1) fake')"

      # ISO 16進／8進エスケープ（\x0\ / \101\）で終わるアトムでもクォート終端を見失わないこと
      assert {:ok, " Call: (1) fake", entry3} =
               TraceParser.split_inline_port(
                 " Call: (1) fake 成功: (1) p(' Call: (1) fake\\x0\\') ? "
               )

      assert entry3.port == :exit
      assert entry3.goal == "p(' Call: (1) fake\\x0\\')"

      assert {:ok, " Call: (1) fake", entry4} =
               TraceParser.split_inline_port(
                 " Call: (1) fake 成功: (1) p(' Call: (1) fake\\101\\') ? "
               )

      assert entry4.port == :exit
      assert entry4.goal == "p(' Call: (1) fake\\101\\')"

      assert {:ok, "", entry5} =
               TraceParser.split_inline_port(" Call: (1) p(0'\\x41\\, ' Call: (1) x\\x27\\') ? ")

      assert entry5.port == :call
      assert entry5.goal == "p(0'\\x41\\, ' Call: (1) x\\x27\\')"
    end

    test "文字コードリテラル（0'a, 0''', 0'\\', 0'\\\\）と識別子直後の 0' を正しく扱う" do
      assert {:ok, "", entry1} =
               TraceParser.split_inline_port(" Call: (1) check(0'a, 0''', 0'\\', 0'\\\\) ? ")

      assert entry1.goal == "check(0'a, 0''', 0'\\', 0'\\\\)"

      # 識別子直後の 0' は文字コードリテラルではなく通常のクォート開始として扱う
      assert {:ok, "", entry2} =
               TraceParser.split_inline_port(" Call: (1) atom0' Call: (1) fake' ? ")

      assert entry2.goal == "atom0' Call: (1) fake'"

      # 全候補でクォートが不対の場合は pos == 0 優先、なければ最右候補へフォールバックする
      assert {:ok, "", entry3} =
               TraceParser.split_inline_port(" Call: (1) foo('' Call: (1) 'unclosed")

      assert entry3.port == :call
      assert entry3.goal == "foo('' Call: (1) 'unclosed"
      assert entry3.leashed? == false

      assert {:ok, "stdout", entry4} =
               TraceParser.split_inline_port("stdout Call: (1) foo('unclosed")

      assert entry4.port == :call
      assert entry4.goal == "foo('unclosed"
      assert entry4.leashed? == false
    end

    test "基数付き整数リテラル（16'ff, 2'1010 等）の直後にあるクォート偽ポートに誤爆しない" do
      assert {:ok, "", entry1} =
               TraceParser.split_inline_port(" Call: (1) p(16'ff, ' Call: (1) fake') ? ")

      assert entry1.port == :call
      assert entry1.goal == "p(16'ff, ' Call: (1) fake')"

      assert {:ok, " Call: (1) fake", entry2} =
               TraceParser.split_inline_port(
                 " Call: (1) fake 成功: (1) p(2'1010, ' Call: (1) fake') ? "
               )

      assert entry2.port == :exit
      assert entry2.goal == "p(2'1010, ' Call: (1) fake')"

      # 識別子直後の 16' や無効桁が続く 10' は通常のクォート開始として扱う
      assert {:ok, "", entry3} =
               TraceParser.split_inline_port(" Call: (1) atom16' Call: (1) fake' ? ")

      assert entry3.goal == "atom16' Call: (1) fake'"

      assert {:ok, "", entry4} =
               TraceParser.split_inline_port(" Call: (1) p(10' Call: (1) fake') ? ")

      assert entry4.goal == "p(10' Call: (1) fake')"
    end

    test "ポートを含まない通常行や複数行は :nomatch を返す" do
      assert TraceParser.split_inline_port("hello world") == :nomatch
      assert TraceParser.split_inline_port("line1\n Call: (1) foo ? ") == :nomatch
    end
  end

  describe "parse_goal_stack/1" do
    test "g コマンド出力から開いているフレームを順序通りに抽出する" do
      output = """
       (3) len([],_G1)
       (2) len([b],_G1)
       (1) len([a,b],_G1)
      """

      assert TraceParser.parse_goal_stack(output) == [
               %{depth: 3, goal: "len([],_G1)"},
               %{depth: 2, goal: "len([b],_G1)"},
               %{depth: 1, goal: "len([a,b],_G1)"}
             ]
    end

    test "UTF-8 ゴールに対応し、空行・ポート行・無関係行を除外する" do
      output = " (2) 親(花子,_G1)\r\n\r\n 呼出: (2) 親(花子,_G1) ? \r\n% コメント\r\n (1)   \r\n"

      assert TraceParser.parse_goal_stack(output) == [
               %{depth: 2, goal: "親(花子,_G1)"}
             ]
    end
  end

  describe "detect_prompt/1" do
    test "各モードのプロンプト単体と本文付きプロンプトを検出し、途中出現は無視する" do
      assert TraceParser.detect_prompt("?- ") == {:ok, :normal, ""}
      assert TraceParser.detect_prompt("[trace] ?- ") == {:ok, :trace, ""}
      assert TraceParser.detect_prompt("[debug] ?- ") == {:ok, :debug, ""}

      assert TraceParser.detect_prompt("N = 1.\n[trace] ?- ") == {:ok, :trace, "N = 1."}
      assert TraceParser.detect_prompt("true.\r\n[debug] ?- ") == {:ok, :debug, "true."}
      assert TraceParser.detect_prompt("line1\n\n?- ") == {:ok, :normal, "line1\n"}

      assert TraceParser.detect_prompt("foo ?- ") == :nomatch
      assert TraceParser.detect_prompt("foo\nbar [trace] ?- ") == :nomatch
      assert TraceParser.detect_prompt(" 呼出: (1) c(_G1) ? ") == :nomatch
      assert TraceParser.detect_prompt("") == :nomatch
    end
  end

  describe "parse_chunk/1" do
    test "1 ステップ停止中のチャンクを正しく解析する" do
      result = TraceParser.parse_chunk(" 呼出: (1) q(_G1) ? ")

      assert result.prompt == nil
      assert result.output_lines == []

      assert [%{port: :call, depth: 1, goal: "q(_G1)", leashed?: true} = entry] = result.entries
      assert result.leashed_entry == entry
    end

    test "leash([none, fail]) のように非停止ポートと末尾停止ポートが混在するチャンクを解析できる" do
      chunk =
        Enum.join(
          [
            " 呼出: (1) c(_G1)",
            " 成功: (1) c(1)",
            " 呼出: (1) 1>1",
            " 失敗: (1) 1>1 ? "
          ],
          "\n"
        )

      result = TraceParser.parse_chunk(chunk)

      assert result.prompt == nil
      assert result.output_lines == []
      assert length(result.entries) == 4
      assert Enum.map(result.entries, & &1.port) == [:call, :exit, :call, :fail]
      assert Enum.map(result.entries, & &1.leashed?) == [false, false, false, true]
      assert result.leashed_entry == List.last(result.entries)
    end

    test "クエリ完了出力・プロンプト・中断出力・改行なし stdout 混在を解析できる" do
      completed = TraceParser.parse_chunk(" 成功: (1) len([a],1)\nN = 1.\n[trace] ?- ")
      assert completed.prompt == :trace
      assert completed.leashed_entry == nil
      assert completed.output_lines == ["N = 1."]
      assert [%{port: :exit, depth: 1, goal: "len([a],1)", leashed?: false}] = completed.entries

      aborted = TraceParser.parse_chunk("% 実行を中断しました\n[trace] ?- ")
      assert aborted.prompt == :trace
      assert aborted.leashed_entry == nil
      assert aborted.entries == []
      assert aborted.output_lines == ["% 実行を中断しました"]

      inline = TraceParser.parse_chunk("hello world 成功: (1) write('hello world') ? ")
      assert inline.prompt == nil
      assert inline.output_lines == ["hello world"]

      assert [%{port: :exit, goal: "write('hello world')", leashed?: true} = entry] =
               inline.entries

      assert inline.leashed_entry == entry
    end

    test "末尾改行付きログ・空入力・不正 UTF-8 を安全に処理できる" do
      with_trailing_nl = TraceParser.parse_chunk(" 呼出: (1) c(3) ? \n")
      assert with_trailing_nl.prompt == nil
      assert with_trailing_nl.output_lines == []
      assert with_trailing_nl.leashed_entry == nil
      assert length(with_trailing_nl.entries) == 1

      assert TraceParser.parse_chunk("") == %{
               entries: [],
               output_lines: [],
               leashed_entry: nil,
               prompt: nil
             }

      prompt_only = TraceParser.parse_chunk("[debug] ?- ")

      assert prompt_only == %{
               entries: [],
               output_lines: [],
               leashed_entry: nil,
               prompt: :debug
             }

      bad_chunk = <<"出力", 0xFF, "\n Call: (1) ok ? ">>
      res = TraceParser.parse_chunk(bad_chunk)
      assert res.output_lines == ["出力\uFFFD"]
      assert res.leashed_entry.goal == "ok"
    end
  end

  describe "port_label/1 と port_label_ja/1" do
    test "全 5 ポート種別の日英ラベルを返す" do
      assert TraceParser.port_label(:call) == "Call"
      assert TraceParser.port_label(:exit) == "Exit"
      assert TraceParser.port_label(:redo) == "Redo"
      assert TraceParser.port_label(:fail) == "Fail"
      assert TraceParser.port_label(:exception) == "Exception"

      assert TraceParser.port_label_ja(:call) == "呼出"
      assert TraceParser.port_label_ja(:exit) == "成功"
      assert TraceParser.port_label_ja(:redo) == "再試行"
      assert TraceParser.port_label_ja(:fail) == "失敗"
      assert TraceParser.port_label_ja(:exception) == "例外"
    end
  end

  describe "extract_query_variables/1" do
    test "Unicode 大文字の変数をアトムの途中や引用内からは抽出しない" do
      query = "p(Γ, Ａ, Ä, ǅ値, 𐐀, Γ, γ, 親子, aΓ, 'Ｂ', 0'Ｃ, _)."
      assert TraceParser.extract_query_variables(query) == ["Γ", "Ａ", "Ä", "ǅ値", "𐐀"]
      assert TraceParser.choice_prompt?("ǅ値 = ' Call: (1) foo'")
      refute TraceParser.choice_prompt?("γ = 1")
    end

    test "名前付き自由変数を出現順・重複なしで抽出し、無名変数・クォート・コメント・数値リテラルを除外する" do
      assert TraceParser.extract_query_variables("grandparent(alice, Who).") == ["Who"]
      assert TraceParser.extract_query_variables("q(B, _A, B).") == ["B", "_A"]
      assert TraceParser.extract_query_variables("p(X_日本語, _太郎, _).") == ["X_日本語", "_太郎"]
      assert TraceParser.extract_query_variables("true.") == []
      assert TraceParser.extract_query_variables("p(_).") == []

      complex =
        "p(X, 'Y', \"Z\", `W`, 0'V, 0''', 0'\\', 0xFF, 1.0E5, foo_Bar) % C1\n /* C2 */ , _Out = 1."

      assert TraceParser.extract_query_variables(complex) == ["X", "_Out"]

      # ISO 16進／8進エスケープ終端クォートや 0'\xFF\ の後にある自由変数を正しく抽出できること
      iso_escaped =
        "p('\\x41\\', Who, \"\\x0\\\", `\\101\\`, 0'\\xFF\\, 0'\\101\\, _Out)."

      assert TraceParser.extract_query_variables(iso_escaped) == ["Who", "_Out"]

      # 基数付き整数リテラル（16'FF / 2'1010 / 36'Z）をクォートや変数と誤認せず後続変数を抽出できること
      radix_query = "X is 16'FF, Y is 2'1010, Z is 36'Z, p(10'Ignored', foo16'AlsoIgnored', Out)."
      assert TraceParser.extract_query_variables(radix_query) == ["X", "Y", "Z", "Out"]
    end
  end

  describe "choice_prompt?/1 と choice_prompt?/2" do
    test "束縛値の引用アトムに含まれるポート表記を解の一部として保持する" do
      for line <- [
            "X = ' Call: (1) foo'",
            "X = f('it''s 例外: (2) bad ? '), Y = b",
            "it's X = [a,'a\\'b Exit: (3) foo']"
          ] do
        assert TraceParser.choice_prompt?(line, vars: ["X"])
        assert %{entries: [], output_lines: [^line]} = TraceParser.parse_chunk(line)

        done = line <> "."
        assert %{entries: [], output_lines: [^done]} = TraceParser.parse_chunk(done <> "\n?- ")
      end
    end

    test "選択点待機中の出力を true、確定済み・プロンプト・ポート行・不正形式を false と判定する" do
      assert TraceParser.choice_prompt?("true")
      assert TraceParser.choice_prompt?("hitrue")
      assert TraceParser.choice_prompt?("X = 1")
      assert TraceParser.choice_prompt?("hiX = 1")
      assert TraceParser.choice_prompt?("X = 1, Y = x")
      assert TraceParser.choice_prompt?("X = ..")
      assert TraceParser.choice_prompt?("X = +.")
      assert TraceParser.choice_prompt?("X_日本語 = 1")
      assert TraceParser.choice_prompt?("_太郎 = 1")
      assert TraceParser.choice_prompt?("output line\n_Var1 = [a,b]")

      refute TraceParser.choice_prompt?("true.")
      refute TraceParser.choice_prompt?("X = 1.")
      refute TraceParser.choice_prompt?("X = ok.")
      refute TraceParser.choice_prompt?("X = +. .")
      refute TraceParser.choice_prompt?("X = 1.\n[trace] ?- ")
      refute TraceParser.choice_prompt?(" 呼出: (1) c(_G1) ? ")
      refute TraceParser.choice_prompt?("X = 1 Call: (1) foo ? ")
      refute TraceParser.choice_prompt?("X = 1\n")
      refute TraceParser.choice_prompt?("false.")
      refute TraceParser.choice_prompt?("foo = 1")
      refute TraceParser.choice_prompt?("")
    end

    test ":vars オプション指定時は自由変数の有無と変数名に従って偽陽性を抑止できる" do
      assert TraceParser.choice_prompt?("true", vars: [])
      assert TraceParser.choice_prompt?("hitrue", vars: [])
      refute TraceParser.choice_prompt?("X = 1", vars: [])
      refute TraceParser.choice_prompt?("true.", vars: [])

      assert TraceParser.choice_prompt?("Who = charlie", vars: ["Who"])
      assert TraceParser.choice_prompt?("hiWho = charlie", vars: ["Who"])
      assert TraceParser.choice_prompt?("X_日本語 = ..", vars: ["X_日本語"])
      assert TraceParser.choice_prompt?("_太郎 = 1, B = 2", vars: ["_太郎", "B"])

      refute TraceParser.choice_prompt?("true", vars: ["Who"])
      refute TraceParser.choice_prompt?("Other = 1", vars: ["Who"])
      refute TraceParser.choice_prompt?("Who = ", vars: ["Who"])
      refute TraceParser.choice_prompt?("Who = charlie.", vars: ["Who"])
    end
  end
end
