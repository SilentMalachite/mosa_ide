defmodule MosaIde.DiagnosticParserTest do
  use ExUnit.Case, async: true

  alias MosaIde.{Builder, DiagnosticParser, Session, TestRunner}

  describe "parse_consult/2" do
    test "日英両ロケールの main.pl:L:C: 形式・列範囲・警告重要度を正確に抽出する" do
      input = """
      main.pl:2:14: 予期しないトークン
      /tmp/mosa_ide_work_abc/main.pl:5:3-9: unexpected token
      ./main.pl:8: warning: singleton variable X
      警告: main.pl:10:2: 未使用変数 Y
      """

      assert DiagnosticParser.parse_consult({:consult_failed, input}) == [
               %{
                 source: :consult,
                 severity: :error,
                 line: 2,
                 column: 14,
                 end_column: nil,
                 message: "予期しないトークン"
               },
               %{
                 source: :consult,
                 severity: :error,
                 line: 5,
                 column: 3,
                 end_column: 9,
                 message: "unexpected token"
               },
               %{
                 source: :consult,
                 severity: :warning,
                 line: 8,
                 column: nil,
                 end_column: nil,
                 message: "warning: singleton variable X"
               },
               %{
                 source: :consult,
                 severity: :warning,
                 line: 10,
                 column: 2,
                 end_column: nil,
                 message: "未使用変数 Y"
               }
             ]
    end

    test "ツール名プレフィックス・全角コロン・Windows ドライブパスに対応し、一般出力の「N行」表記を誤抽出しない" do
      input = """
      mosa: main.pl:3:7: 構文エラー
      警告：main.pl:6:4：未使用の単一変数 W
      C:\\Users\\dev\\work\\main.pl:9:2-5: unexpected operator
      10行のデータを出力しました
      """

      assert DiagnosticParser.parse_consult(input) == [
               %{
                 source: :consult,
                 severity: :error,
                 line: 3,
                 column: 7,
                 end_column: nil,
                 message: "構文エラー"
               },
               %{
                 source: :consult,
                 severity: :warning,
                 line: 6,
                 column: 4,
                 end_column: nil,
                 message: "未使用の単一変数 W"
               },
               %{
                 source: :consult,
                 severity: :error,
                 line: 9,
                 column: 2,
                 end_column: 5,
                 message: "unexpected operator"
               }
             ]
    end

    test "mosa の日本語構文エラーから「行 N 列 M」を抽出し、他ファイルや一般出力は除外する" do
      message = "構文エラー: 行 1 列 13: 使えない文字 '`'"
      input = message <> "\n構文エラー: helper.pl 行 2 列 1\n実行 5 列 2\n構文エラー: 行 7: EOF"

      assert [
               %{source: :consult, severity: :error, line: 1, column: 13, message: ^message},
               %{line: 7, column: nil}
             ] = DiagnosticParser.parse_consult(input)

      result = Builder.parse_output(1, "", "main.pl: 行 3、列 8：不正な文字\nmain.pl: 実行 4 列 2")
      assert [%{source: :build, line: 3, column: 8}] = DiagnosticParser.parse_build_result(result)
    end

    test "ファイル名省略の日英構文エラー表記（line N / N行目）を抽出し、他ファイル言及時は除外する" do
      input = """
      syntax error at line 4, column 7: missing period
      構文エラー: 12行目 3列目 括弧が閉じていません
      syntax error in helper.pl at line 99
      """

      assert DiagnosticParser.parse_consult(input) == [
               %{
                 source: :consult,
                 severity: :error,
                 line: 4,
                 column: 7,
                 end_column: nil,
                 message: "syntax error at line 4, column 7: missing period"
               },
               %{
                 source: :consult,
                 severity: :error,
                 line: 12,
                 column: 3,
                 end_column: nil,
                 message: "構文エラー: 12行目 3列目 括弧が閉じていません"
               }
             ]
    end

    test "ファイル名を伴わない line N / N行目 は構文エラー表記で始まる行に限定し、一般メッセージを誤抽出しない" do
      input = """
      library lists, line 40: oops
      goal failed at line 3
      読み込み中: 5行目 で処理しました
      mosa: syntax error at line 6: unexpected end of file
      Error: syntax error, line 7 column 2
      エラー: 構文エラー 8行目
      """

      assert DiagnosticParser.parse_consult(input)
             |> Enum.map(&{&1.line, &1.column}) == [{6, nil}, {7, 2}, {8, nil}]

      # test / build の stderr ではファイル名省略表記を一切解釈しない
      assert DiagnosticParser.parse_test_result(%{
               status: :failed,
               failures: [],
               unmatched_stderr: "syntax error at line 2"
             }) == []
    end

    test "行頭に前置句がある main.pl:L:C: 形式を行内から抽出し、類似名・他ファイルは除外する" do
      input = """
      Syntax error: main.pl:3:5: bad token
      Warning in consult: /tmp/work/main.pl:4: singleton variable X
      [load] main.pl:9:1-4: missing period
      while loading "main.pl":11:2: operator expected
      note: foo_main.pl:12:1: similar name
      note: main.pl.bak:13:1: backup
      lists.pl:42:3: error near main.pl:14:1: nested
      at 12:30: unrelated time
      """

      assert DiagnosticParser.parse_consult(input) == [
               %{
                 source: :consult,
                 severity: :error,
                 line: 3,
                 column: 5,
                 end_column: nil,
                 message: "bad token"
               },
               %{
                 source: :consult,
                 severity: :warning,
                 line: 4,
                 column: nil,
                 end_column: nil,
                 message: "singleton variable X"
               },
               %{
                 source: :consult,
                 severity: :error,
                 line: 9,
                 column: 1,
                 end_column: 4,
                 message: "missing period"
               },
               %{
                 source: :consult,
                 severity: :error,
                 line: 11,
                 column: 2,
                 end_column: nil,
                 message: "operator expected"
               }
             ]

      # 成功時の警告抽出でも行内のファイル名明示形式を扱えること
      assert [%{severity: :warning, line: 4}] =
               DiagnosticParser.parse_consult_warnings(
                 "Warning in consult: main.pl:4: singleton variable X\nSyntax error: main.pl:3:5: bad"
               )
    end

    test "main.pl 以外のファイル（標準ライブラリや類似名ファイル）を確実に除外する" do
      input = """
      lists.pl:42:3: ライブラリ内エラー
      /usr/local/lib/mosa/ordsets.pl:15:1: internal error
      foo_main.pl:3:1: 類似ファイル名エラー
      main.pl.bak:4:1: バックアップファイルエラー
      main.pl:6:2: 対象ファイルのエラー
      """

      assert DiagnosticParser.parse_consult(input) == [
               %{
                 source: :consult,
                 severity: :error,
                 line: 6,
                 column: 2,
                 end_column: nil,
                 message: "対象ファイルのエラー"
               }
             ]
    end

    test "ANSI エスケープ・不正 UTF-8・行番号 0・逆転列範囲・上限超過を安全に処理する" do
      invalid_utf8 = "main.pl:3:1: bad " <> <<0xFF, 0xFE>> <> " bytes"

      input =
        Enum.join(
          [
            "\e[31mmain.pl:2:5-2: 逆転した列範囲\e[0m",
            "main.pl:0:1: 行番号0は無効",
            "main.pl:999999999:9999999: 巨大行番号クランプ",
            invalid_utf8
          ],
          "\n"
        )

      results = DiagnosticParser.parse_consult(input)

      assert [
               %{line: 2, column: 5, end_column: nil, message: "逆転した列範囲"},
               %{line: 1_000_000, column: 100_000, end_column: nil, message: "巨大行番号クランプ"},
               %{line: 3, column: 1, end_column: nil, message: msg}
             ] = results

      assert String.valid?(msg)
      assert msg =~ "bad"
    end

    test "最大件数上限・最大メッセージ長上限および重複排除を適用する" do
      long_msg = String.duplicate("あ", 600)

      repeated_lines =
        [
          "main.pl:1:1: 重複メッセージ",
          "main.pl:1:1: 重複メッセージ",
          "main.pl:2:1: #{long_msg}"
        ] ++ Enum.map(3..150, fn n -> "main.pl:#{n}:1: error #{n}" end)

      results = DiagnosticParser.parse_consult(Enum.join(repeated_lines, "\n"))

      assert length(results) == 100
      assert Enum.at(results, 0).line == 1
      assert Enum.at(results, 1).line == 2
      assert String.length(Enum.at(results, 1).message) == 500
      assert String.ends_with?(Enum.at(results, 1).message, "...")
    end
  end

  describe "parse_test_result/2" do
    test "失敗したゴール中の文字列を行番号と誤認せず、失敗一覧は保持する" do
      stderr = """
      main.pl: write('line 3'),fail
      main.pl: write('4行目'),fail
      main.pl: warning('line 5')
      main.pl: syntax error at line 6, column 2: missing period
      """

      result = TestRunner.parse_output(1, "", stderr)

      assert result.failure_count == 4

      assert [%{source: :test, severity: :error, line: 6, column: 2}] =
               DiagnosticParser.parse_test_result(result)
    end

    test "failures と unmatched_stderr から対象ファイルの行・列診断を抽出し、行情報のない失敗や合格時は空にする" do
      assert DiagnosticParser.parse_test_result(%{status: :passed, failures: []}) == []

      result = %{
        status: :failed,
        failures: [
          %{index: 1, file: "main.pl", detail: "3:10: 構文エラー"},
          %{index: 2, file: "main.pl", detail: "p(2)"},
          %{index: 3, file: "other.pl", detail: "7:1: 他ファイルエラー"}
        ],
        unmatched_stderr: """
        main.pl:3:10: 構文エラー
        /tmp/work/main.pl:9: warning: singleton variable Z
        lists.pl:20:1: ignored
        """
      }

      assert DiagnosticParser.parse_test_result(result) == [
               %{
                 source: :test,
                 severity: :error,
                 line: 3,
                 column: 10,
                 end_column: nil,
                 message: "構文エラー"
               },
               %{
                 source: :test,
                 severity: :warning,
                 line: 9,
                 column: nil,
                 end_column: nil,
                 message: "warning: singleton variable Z"
               }
             ]
    end
  end

  describe "parse_build_result/2" do
    test "一般メッセージ内の行番号を除外し、位置や警告で始まる診断は保持する" do
      stderr = """
      main.pl: processing line 3
      main.pl: 読み込み中: 4行目を処理しました
      main.pl: line 5, column 3: unexpected token
      main.pl: 警告：6行目 2列目 未使用変数 X
      """

      result = Builder.parse_output(1, "", stderr)

      assert [
               %{source: :build, severity: :error, line: 5, column: 3},
               %{source: :build, severity: :warning, line: 6, column: 2}
             ] = DiagnosticParser.parse_build_result(result)
    end

    test "diagnostics から main.pl のみ抽出し mosac 本体エラーを除外する" do
      assert DiagnosticParser.parse_build_result(%{status: :succeeded, diagnostics: []}) == []

      result = %{
        status: :failed,
        diagnostics: [
          %{index: 1, file: "main.pl", detail: "2:14: 予期しないトークン"},
          %{index: 2, file: "main.pl", detail: "5: 演算子エラー"},
          %{index: 3, file: "mosac", detail: "C++20 のコンパイラが見つかりません"}
        ],
        unmatched_stderr: "main.pl:8:3: 警告: 未使用述語"
      }

      assert DiagnosticParser.parse_build_result(result) == [
               %{
                 source: :build,
                 severity: :error,
                 line: 2,
                 column: 14,
                 end_column: nil,
                 message: "予期しないトークン"
               },
               %{
                 source: :build,
                 severity: :error,
                 line: 5,
                 column: nil,
                 end_column: nil,
                 message: "演算子エラー"
               },
               %{
                 source: :build,
                 severity: :warning,
                 line: 8,
                 column: 3,
                 end_column: nil,
                 message: "警告: 未使用述語"
               }
             ]

      # TestRunner / Builder の parse_output が列範囲（L:C1-C2）付き stderr 行を構造化保持できること
      parsed_test = TestRunner.parse_output(1, "", "main.pl:4:2-8: unexpected token\n")

      assert [%{line: 4, column: 2, end_column: 8, source: :test}] =
               DiagnosticParser.parse_test_result(parsed_test)

      parsed_build = Builder.parse_output(1, "", "main.pl:7:3-11: syntax error\n")

      assert [%{line: 7, column: 3, end_column: 11, source: :build}] =
               DiagnosticParser.parse_build_result(parsed_build)
    end
  end

  describe "to_monaco_markers/1" do
    test "診断構造体リストを JSON エンコード可能なマーカー配列へ変換する" do
      markers =
        DiagnosticParser.parse_consult("main.pl:4:9: unexpected token")
        |> DiagnosticParser.to_monaco_markers()

      assert markers == [
               %{
                 source: "consult",
                 severity: "error",
                 line: 4,
                 column: 9,
                 end_column: nil,
                 message: "unexpected token"
               }
             ]

      assert {:ok, _json} = Jason.encode(markers)
    end
  end

  describe "実機バイナリとの結合検証" do
    @tag :requires_mosa
    test "Session.consult/2 の実構文エラー出力から行・列を抽出できる" do
      session = start_supervised!(Session)
      code = "parent(alice, bob).\nbad_syntax(X :- Y.\n"

      assert {:error, {:consult_failed, message}} = Session.consult(session, code)

      assert [%{source: :consult, severity: :error, line: 2, column: col, message: parsed_msg}] =
               DiagnosticParser.parse_consult({:consult_failed, message})

      assert is_integer(col) and col >= 1
      assert parsed_msg != ""
    end

    @tag :requires_mosac
    test "Builder.build/2 の実構文エラー出力から行・列を抽出できる" do
      code = "parent(alice, bob).\nbad_syntax(X :- Y.\n"

      assert {:ok, result} = Builder.build(code)
      assert result.status == :failed

      assert [%{source: :build, severity: :error, line: 2, column: col, message: parsed_msg} | _] =
               DiagnosticParser.parse_build_result(result)

      assert is_integer(col) and col >= 1
      assert parsed_msg != ""
    end
  end
end
