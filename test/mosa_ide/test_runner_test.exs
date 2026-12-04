defmodule MosaIde.TestRunnerTest do
  use ExUnit.Case, async: true

  alias MosaIde.{MosaBin, TestRunner}

  describe "parse_output/4 の出力パース" do
    test "終了コード 0 かつ空出力の場合は :passed を返す" do
      result = TestRunner.parse_output(0, "", "", duration_ms: 12)

      assert result == %{
               status: :passed,
               exit_status: 0,
               duration_ms: 12,
               failures: [],
               failure_count: 0,
               stdout: "",
               stderr: "",
               unmatched_stderr: "",
               raw_output: "",
               summary: "すべてのテストが合格しました。"
             }
    end

    test "終了コード 0 で標準出力がある場合は改行を正規化して stdout に保持する" do
      stdout = "ran(a)\r\nran(b)\r\n"
      result = TestRunner.parse_output(0, stdout, "", duration_ms: 35)

      assert result.status == :passed
      assert result.exit_status == 0
      assert result.duration_ms == 35
      assert result.failures == []
      assert result.failure_count == 0
      assert result.stdout == "ran(a)\nran(b)"
      assert result.stderr == ""
      assert result.unmatched_stderr == ""
      assert result.raw_output == "ran(a)\nran(b)"
      assert result.summary == "すべてのテストが合格しました。"
    end

    test "終了コード 0 で stderr に出力がある場合は unmatched_stderr にも保持する" do
      result = TestRunner.parse_output(0, "", "debug warning\n", duration_ms: 10)

      assert result.status == :passed
      assert result.stderr == "debug warning"
      assert result.unmatched_stderr == "debug warning"
    end

    test "終了コード 1 で日本語または英語の試験なしメッセージを :no_tests として判定する" do
      ja_result = TestRunner.parse_output(1, "", "mosatest: main.pl に試験がありません\n")
      assert ja_result.status == :no_tests
      assert ja_result.failures == []
      assert ja_result.failure_count == 0
      assert ja_result.stdout == ""
      assert ja_result.unmatched_stderr == ""
      assert ja_result.summary == "実行対象のテスト（test/3）が見つかりませんでした。"

      en_result = TestRunner.parse_output(1, "", "mosatest: no tests in /tmp/work/main.pl\n")
      assert en_result.status == :no_tests
      assert en_result.failures == []
      assert en_result.failure_count == 0
      assert en_result.stdout == ""
      assert en_result.unmatched_stderr == ""

      with_warn =
        TestRunner.parse_output(
          1,
          "",
          "warning: unused predicate\nmosatest: main.pl に試験がありません\n"
        )

      assert with_warn.status == :no_tests
      assert with_warn.unmatched_stderr == "warning: unused predicate"
    end

    test "改行なし stdout と stderr の失敗出力が混ざらず分離維持される" do
      stdout = "hello"
      stderr = "main.pl: write(hello),fail\nmain.pl: _ is 1//0\n"

      result = TestRunner.parse_output(1, stdout, stderr, filename: "main.pl", duration_ms: 48)

      assert result.status == :failed
      assert result.exit_status == 1
      assert result.duration_ms == 48
      assert result.failure_count == 2

      assert result.failures == [
               %{index: 1, file: "main.pl", detail: "write(hello),fail"},
               %{index: 2, file: "main.pl", detail: "_ is 1//0"}
             ]

      assert result.stdout == "hello"
      assert result.summary == "2 件のテスト失敗またはエラーがあります。"
    end

    test "stdout 内に偽の診断行や試験なし文言が出力されても失敗項目や :no_tests に誤分類しない" do
      stdout = "main.pl: fake_from_stdout\nmosatest: main.pl に試験がありません\n"
      stderr = "main.pl: real_failure\n"

      result = TestRunner.parse_output(1, stdout, stderr, filename: "main.pl")

      assert result.status == :failed
      assert result.failure_count == 1
      assert result.failures == [%{index: 1, file: "main.pl", detail: "real_failure"}]
      assert result.stdout == "main.pl: fake_from_stdout\nmosatest: main.pl に試験がありません"
      assert result.unmatched_stderr == ""
    end

    test "stderr に失敗行と試験なし文言・別ファイルエラー行が混在する場合は :failed を優先し未抽出行を unmatched_stderr に保持する" do
      stderr = """
      mosatest: main.pl に試験がありません
      main.pl: real_failure
      helper.pl:3:1: syntax error
      """

      result = TestRunner.parse_output(1, "", stderr, filename: "main.pl")

      assert result.status == :failed
      assert result.failure_count == 1
      assert result.failures == [%{index: 1, file: "main.pl", detail: "real_failure"}]

      assert result.unmatched_stderr ==
               "mosatest: main.pl に試験がありません\nhelper.pl:3:1: syntax error"
    end

    test "行・列番号付き診断行（<file>:<line>:<col>: ）および file_path プレフィックスを抽出できる" do
      stderr = """
      main.pl:2:1: 予期しないトークン
      main.pl:12: 引数不足
      /tmp/work_123/main.pl: 構文エラー
      """

      result =
        TestRunner.parse_output(1, "", stderr,
          filename: "main.pl",
          file_path: "/tmp/work_123/main.pl"
        )

      assert result.status == :failed
      assert result.failure_count == 3

      assert result.failures == [
               %{index: 1, file: "main.pl", detail: "2:1: 予期しないトークン"},
               %{index: 2, file: "main.pl", detail: "12: 引数不足"},
               %{index: 3, file: "main.pl", detail: "構文エラー"}
             ]

      assert result.stdout == ""
    end

    test "非 UTF-8 バイト列を含む stdout / stderr が有効な UTF-8 へサニタイズされ JSON エンコード可能であること" do
      stdout = "ok_" <> <<0xFF, 0xFE>> <> "_tail\n"
      stderr = "main.pl: bad_" <> <<0x80>> <> "\n"

      result = TestRunner.parse_output(1, stdout, stderr, filename: "main.pl")

      assert String.valid?(result.stdout)
      assert String.valid?(result.stderr)
      assert String.valid?(result.unmatched_stderr)
      assert String.valid?(result.raw_output)
      assert [%{index: 1, file: "main.pl", detail: detail}] = result.failures
      assert String.valid?(detail)
      assert result.stdout =~ "\uFFFD"
      assert detail =~ "\uFFFD"
      assert is_binary(Jason.encode!(result))
    end

    test "終了コードが非 0 で stderr に診断行がない場合は :error を返す" do
      stderr = "unexpected fatal error\n"
      result = TestRunner.parse_output(2, "", stderr)

      assert result.status == :error
      assert result.exit_status == 2
      assert result.failures == []
      assert result.failure_count == 0
      assert result.stderr == "unexpected fatal error"
      assert result.unmatched_stderr == "unexpected fatal error"
      assert result.summary == "mosatest の実行がエラーで終了しました（終了コード: 2）。"
    end

    test "終了コード 153（SIGXFSZ）ではファイルサイズ上限超過の案内を summary に含める" do
      result = TestRunner.parse_output(153, "", "")

      assert result.status == :error
      assert result.exit_status == 153
      assert result.summary =~ "SIGXFSZ"
      assert result.summary =~ "ファイルサイズ上限超過"
    end

    test "行番号もメッセージも空の診断行は空の失敗項目にせず unmatched_stderr へ回す" do
      stderr = "main.pl:   \nmain.pl:10:  \nmain.pl: real_failure\n"
      result = TestRunner.parse_output(1, "", stderr, filename: "main.pl")

      assert result.status == :failed
      assert result.failure_count == 2

      assert result.failures == [
               %{index: 1, file: "main.pl", detail: "10"},
               %{index: 2, file: "main.pl", detail: "real_failure"}
             ]

      assert result.unmatched_stderr == "main.pl:   "
    end
  end

  describe "入力検証とモックバイナリによる異常系・安全性検証" do
    setup do
      token = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
      tmp_dir = Path.join(System.tmp_dir!(), "test_runner_mock_#{token}")

      File.mkdir!(tmp_dir)

      on_exit(fn ->
        File.rm_rf!(tmp_dir)
      end)

      {:ok, tmp_dir: tmp_dir}
    end

    test "不正な UTF-8・ヌルバイト・不正オプションをバイナリ起動前に拒否する", %{
      tmp_dir: tmp_dir
    } do
      valid_bin = create_mock_mosatest!(tmp_dir, "ok", ~s(echo "mosa 0.5.2"\nexit 0))

      assert {:error, :invalid_utf8} = TestRunner.run(<<0xFF, 0xFE>>, mosatest_bin: valid_bin)
      assert {:error, :invalid_source} = TestRunner.run("a(1).\0", mosatest_bin: valid_bin)

      assert {:error, :invalid_options} =
               TestRunner.run("test(a, true, true).", timeout: 0, mosatest_bin: valid_bin)

      assert {:error, :invalid_options} =
               TestRunner.run("test(a, true, true).",
                 version_timeout: -1,
                 mosatest_bin: valid_bin
               )

      assert {:error, :invalid_options} =
               TestRunner.run("test(a, true, true).",
                 max_output_bytes: 0,
                 mosatest_bin: valid_bin
               )

      assert {:error, :invalid_options} =
               TestRunner.run("test(a, true, true).",
                 owner: :not_a_pid,
                 mosatest_bin: valid_bin
               )

      assert {:error, :invalid_options} =
               TestRunner.run("test(a, true, true).", lang: 123, mosatest_bin: valid_bin)

      assert {:error, :invalid_mosatest_bin} =
               TestRunner.run("test(a, true, true).", mosatest_bin: :invalid)

      for bad_name <- [
            "../evil.pl",
            "sub/test.pl",
            "a\\b.pl",
            "main.txt",
            ".pl",
            "..pl",
            "",
            "-version.pl",
            "-h.pl",
            "bad\nname.pl",
            "bad\rname.pl",
            "bad\tname.pl",
            "bad\x7Fname.pl"
          ] do
        assert {:error, :invalid_options} =
                 TestRunner.run("test(a, true, true).",
                   filename: bad_name,
                   mosatest_bin: valid_bin
                 )
      end
    end

    test "stdout と stderr の合計サイズが max_output_bytes ちょうどなら成功し、1 バイト超過で :output_overflow を返す",
         %{tmp_dir: tmp_dir} do
      exact_bin =
        create_mock_mosatest!(
          tmp_dir,
          "exact_bytes",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          printf "12345"
          printf "67890" >&2
          exit 0
          """
        )

      assert {:ok, result} =
               TestRunner.run("test(a, true, true).",
                 mosatest_bin: exact_bin,
                 max_output_bytes: 10
               )

      assert result.status == :passed
      assert result.stdout == "12345"
      assert result.stderr == "67890"

      assert {:error, :output_overflow} =
               TestRunner.run("test(a, true, true).",
                 mosatest_bin: exact_bin,
                 max_output_bytes: 9
               )
    end

    test "非対応バージョン（mosa 0.4.0）および --version の異常終了を検出する", %{
      tmp_dir: tmp_dir
    } do
      old_ver_bin =
        create_mock_mosatest!(
          tmp_dir,
          "old_ver",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.4.0"
            exit 0
          fi
          exit 0
          """
        )

      assert {:error, {:unsupported_version, "mosa 0.4.0"}} =
               TestRunner.run("test(a, true, true).", mosatest_bin: old_ver_bin)

      fail_ver_bin =
        create_mock_mosatest!(
          tmp_dir,
          "fail_ver",
          """
          if [ "$1" = "--version" ]; then
            echo "bad flag" >&2
            exit 1
          fi
          exit 0
          """
        )

      assert {:error, {:unsupported_version, {1, "bad flag"}}} =
               TestRunner.run("test(a, true, true).", mosatest_bin: fail_ver_bin)
    end

    test "--version 確認も隔離された一時作業ディレクトリを作業ディレクトリとして実行され終了後に削除される", %{
      tmp_dir: tmp_dir
    } do
      ver_dir_file = Path.join(tmp_dir, "ver_pwd")
      run_dir_file = Path.join(tmp_dir, "run_pwd")

      pwd_check_bin =
        create_mock_mosatest!(
          tmp_dir,
          "pwd_check",
          """
          if [ "$1" = "--version" ]; then
            pwd > "#{ver_dir_file}"
            echo "mosa 0.5.2"
            exit 0
          fi
          pwd > "#{run_dir_file}"
          exit 0
          """
        )

      assert {:ok, result} = TestRunner.run("test(a, true, true).", mosatest_bin: pwd_check_bin)
      assert result.status == :passed

      ver_dir = ver_dir_file |> File.read!() |> String.trim()
      run_dir = run_dir_file |> File.read!() |> String.trim()

      assert Path.basename(ver_dir) =~ ~r/^mosa_ide_test_/
      assert ver_dir == run_dir
      assert ver_dir != File.cwd!()
      assert wait_until(fn -> not File.exists?(ver_dir) end)
    end

    test "バージョン確認タイムアウト時にサブプロセスを終了して :version_check_timeout を返す", %{
      tmp_dir: tmp_dir
    } do
      pid_file = Path.join(tmp_dir, "ver_pid")

      hang_ver_bin =
        create_mock_mosatest!(
          tmp_dir,
          "hang_ver",
          """
          if [ "$1" = "--version" ]; then
            echo "$$" > "#{pid_file}"
            exec sleep 30
          fi
          exit 0
          """
        )

      assert {:error, :version_check_timeout} =
               TestRunner.run("test(a, true, true).",
                 mosatest_bin: hang_ver_bin,
                 version_timeout: 300
               )

      assert File.regular?(pid_file)
      os_pid = pid_file |> File.read!() |> String.trim() |> String.to_integer()
      assert wait_until(fn -> not os_process_alive?(os_pid) end)
    end

    test "テスト実行タイムアウト時に OS プロセスを強制終了し一時作業ディレクトリを削除する", %{
      tmp_dir: tmp_dir
    } do
      pid_file = Path.join(tmp_dir, "run_pid")
      dir_file = Path.join(tmp_dir, "run_dir")

      hang_run_bin =
        create_mock_mosatest!(
          tmp_dir,
          "hang_run",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          echo "$$" > "#{pid_file}"
          pwd > "#{dir_file}"
          exec sleep 30
          """
        )

      assert {:error, :timeout} =
               TestRunner.run("test(a, true, true).",
                 mosatest_bin: hang_run_bin,
                 timeout: 300
               )

      os_pid = pid_file |> File.read!() |> String.trim() |> String.to_integer()
      recorded_work_dir = dir_file |> File.read!() |> String.trim()

      assert wait_until(fn -> not os_process_alive?(os_pid) end)
      assert wait_until(fn -> not File.exists?(recorded_work_dir) end)
    end

    test "出力サイズ上限超過時（stdout / stderr いずれも）に :output_overflow を返し作業ディレクトリを削除する",
         %{tmp_dir: tmp_dir} do
      pid_file = Path.join(tmp_dir, "overflow_pid")
      dir_file = Path.join(tmp_dir, "overflow_dir")

      flood_stdout_bin =
        create_mock_mosatest!(
          tmp_dir,
          "flood_stdout",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          echo "$$" > "#{pid_file}"
          pwd > "#{dir_file}"
          while :; do
            printf "0123456789abcdef0123456789abcdef\\n"
          done
          """
        )

      assert {:error, :output_overflow} =
               TestRunner.run("test(a, true, true).",
                 mosatest_bin: flood_stdout_bin,
                 max_output_bytes: 512,
                 timeout: 3_000
               )

      os_pid = pid_file |> File.read!() |> String.trim() |> String.to_integer()
      recorded_work_dir = dir_file |> File.read!() |> String.trim()

      assert wait_until(fn -> not os_process_alive?(os_pid) end)
      assert wait_until(fn -> not File.exists?(recorded_work_dir) end)

      stderr_dir_file = Path.join(tmp_dir, "overflow_stderr_dir")

      large_stderr_bin =
        create_mock_mosatest!(
          tmp_dir,
          "large_stderr",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          pwd > "#{stderr_dir_file}"
          i=0
          while [ "$i" -lt 40 ]; do
            printf "0123456789abcdef0123456789abcdef\\n" >&2
            i=$((i + 1))
          done
          exit 1
          """
        )

      assert {:error, :output_overflow} =
               TestRunner.run("test(a, true, true).",
                 mosatest_bin: large_stderr_bin,
                 max_output_bytes: 256,
                 timeout: 3_000
               )

      stderr_work_dir = stderr_dir_file |> File.read!() |> String.trim()
      assert wait_until(fn -> not File.exists?(stderr_work_dir) end)

      # 終了せず stderr へ書き続けるプロセスもタイムアウトを待たずに実行中検知して強制終了・削除する
      flood_stderr_pid_file = Path.join(tmp_dir, "flood_stderr_pid")
      flood_stderr_dir_file = Path.join(tmp_dir, "flood_stderr_dir")

      flood_stderr_bin =
        create_mock_mosatest!(
          tmp_dir,
          "flood_stderr",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          trap '' XFSZ 2>/dev/null || true
          echo "$$" > "#{flood_stderr_pid_file}"
          pwd > "#{flood_stderr_dir_file}"
          while :; do
            printf "0123456789abcdef0123456789abcdef\\n" >&2
          done
          """
        )

      started_at = System.monotonic_time(:millisecond)

      assert {:error, :output_overflow} =
               TestRunner.run("test(a, true, true).",
                 mosatest_bin: flood_stderr_bin,
                 max_output_bytes: 512,
                 timeout: 3_000
               )

      elapsed_ms = System.monotonic_time(:millisecond) - started_at
      assert elapsed_ms < 1_500

      flood_stderr_os_pid =
        flood_stderr_pid_file |> File.read!() |> String.trim() |> String.to_integer()

      flood_stderr_work_dir = flood_stderr_dir_file |> File.read!() |> String.trim()

      assert wait_until(fn -> not os_process_alive?(flood_stderr_os_pid) end)
      assert wait_until(fn -> not File.exists?(flood_stderr_work_dir) end)
    end

    test "呼び出し元プロセスが {:shutdown, :cancel} で中断された場合、mosatest プロセスと一時ディレクトリが確実に片付く",
         %{tmp_dir: tmp_dir} do
      pid_file = Path.join(tmp_dir, "cancel_pid")
      dir_file = Path.join(tmp_dir, "cancel_dir")

      cancel_bin =
        create_mock_mosatest!(
          tmp_dir,
          "cancel",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          echo "$$" > "#{pid_file}"
          pwd > "#{dir_file}"
          exec sleep 30
          """
        )

      {caller_pid, caller_ref} =
        spawn_monitor(fn ->
          TestRunner.run("test(a, true, true).", mosatest_bin: cancel_bin, timeout: 10_000)
        end)

      assert wait_until(fn -> File.regular?(pid_file) and File.regular?(dir_file) end)

      os_pid = pid_file |> File.read!() |> String.trim() |> String.to_integer()
      recorded_work_dir = dir_file |> File.read!() |> String.trim()
      assert File.dir?(recorded_work_dir)
      assert os_process_alive?(os_pid)

      Process.exit(caller_pid, {:shutdown, :cancel})
      assert_receive {:DOWN, ^caller_ref, :process, ^caller_pid, {:shutdown, :cancel}}, 2_000

      assert wait_until(fn -> not os_process_alive?(os_pid) end)
      assert wait_until(fn -> not File.exists?(recorded_work_dir) end)
    end

    test ":owner プロセスが :normal 終了した場合、呼び出し元が生存していても即座に強制終了・クリーンアップされる",
         %{tmp_dir: tmp_dir} do
      pid_file = Path.join(tmp_dir, "owner_pid")
      dir_file = Path.join(tmp_dir, "owner_dir")

      owner_bin =
        create_mock_mosatest!(
          tmp_dir,
          "owner_cancel",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          echo "$$" > "#{pid_file}"
          pwd > "#{dir_file}"
          exec sleep 30
          """
        )

      {owner_pid, owner_ref} =
        spawn_monitor(fn ->
          receive do
            :stop -> :ok
          end
        end)

      test_pid = self()

      {caller_pid, caller_ref} =
        spawn_monitor(fn ->
          res =
            TestRunner.run("test(a, true, true).",
              mosatest_bin: owner_bin,
              owner: owner_pid,
              timeout: 10_000
            )

          send(test_pid, {:runner_result, res})
        end)

      assert wait_until(fn -> File.regular?(pid_file) and File.regular?(dir_file) end)

      os_pid = pid_file |> File.read!() |> String.trim() |> String.to_integer()
      recorded_work_dir = dir_file |> File.read!() |> String.trim()
      assert os_process_alive?(os_pid)
      assert File.dir?(recorded_work_dir)

      # リンクに頼らず :owner の :normal 終了だけで即座に中断・終了することを検証する
      send(owner_pid, :stop)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner_pid, :normal}, 2_000
      assert_receive {:runner_result, {:error, :cancelled}}, 2_000
      assert_receive {:DOWN, ^caller_ref, :process, ^caller_pid, :normal}, 2_000

      assert wait_until(fn -> not os_process_alive?(os_pid) end)
      assert wait_until(fn -> not File.exists?(recorded_work_dir) end)
    end
  end

  describe "実 mosatest バイナリ連携" do
    @describetag :requires_mosatest

    setup do
      case MosaBin.resolve_mosatest() do
        {:ok, mosatest_bin} ->
          {:ok, mosatest_bin: mosatest_bin}

        {:error, reason} ->
          flunk("""
          mosatest バイナリを解決できませんでした（理由: #{inspect(reason)}）。
          環境変数 MOSATEST_BIN_PATH または MOSA_BIN_PATH を確認してください。
          """)
      end
    end

    test "全件合格（true・fail・solutions・error・日本語テスト）で :passed を返す" do
      source = """
      parent(alice, bob).
      parent(bob, charlie).
      grandparent(X, Z) :- parent(X, Y), parent(Y, Z).

      test(grandparent_ok, grandparent(alice, charlie), true).
      test(grandparent_fail, grandparent(charlie, alice), fail).
      test(grandparent_solutions, grandparent(alice, Who), solutions([Who = charlie])).
      test('日本語テスト', (X = こんにちは, X == こんにちは), true).
      test(div_zero, _ is 1 // 0, error(evaluation_error(zero_divisor))).
      """

      assert {:ok, result} = TestRunner.run(source)
      assert result.status == :passed
      assert result.exit_status == 0
      assert result.failures == []
      assert result.failure_count == 0
      assert result.stdout == ""
      assert result.stderr == ""
      assert result.summary == "すべてのテストが合格しました。"
      assert is_integer(result.duration_ms) and result.duration_ms >= 0
    end

    test "合格と不合格の混在および write/1 標準出力（改行なし含む）を正しく分離・構造化する" do
      source = """
      run_log(Name) :- write(user_output, ran(Name)), nl(user_output).

      test(pass_case, run_log(a), true).
      test(fail_case, (run_log(b), fail), true).
      test(wrong_sol, (X = 1), solutions([X = 2])).
      """

      assert {:ok, result} = TestRunner.run(source)
      assert result.status == :failed
      assert result.exit_status == 1
      assert result.failure_count == 2

      assert [
               %{index: 1, file: "main.pl", detail: detail_1},
               %{index: 2, file: "main.pl", detail: detail_2}
             ] = result.failures

      assert detail_1 =~ "run_log(b)"
      assert detail_2 =~ "X=1"
      assert result.stdout =~ "ran(a)"
      assert result.stdout =~ "ran(b)"
      assert result.summary == "2 件のテスト失敗またはエラーがあります。"

      no_nl_source = """
      test(no_nl, (write(hello), fail), true).
      """

      assert {:ok, no_nl_result} = TestRunner.run(no_nl_source)
      assert no_nl_result.status == :failed
      assert no_nl_result.failure_count == 1
      assert no_nl_result.stdout == "hello"
      assert [%{index: 1, file: "main.pl", detail: no_nl_detail}] = no_nl_result.failures
      assert no_nl_detail =~ "write(hello)"
    end

    test "test/3 を含まない有効な Prolog コードで :no_tests を返す" do
      source = """
      parent(alice, bob).
      """

      assert {:ok, result} = TestRunner.run(source)
      assert result.status == :no_tests
      assert result.exit_status == 1
      assert result.failures == []
      assert result.failure_count == 0
      assert result.summary == "実行対象のテスト（test/3）が見つかりませんでした。"
    end

    test "構文エラーおよび halt(0) による読み込み停止を :failed として詳細付きで返す" do
      syntax_err_source = "broken(a, b\n"
      assert {:ok, syntax_result} = TestRunner.run(syntax_err_source)
      assert syntax_result.status == :failed
      assert syntax_result.failure_count == 1
      assert syntax_result.stdout == ""
      assert [%{index: 1, file: "main.pl", detail: syntax_detail}] = syntax_result.failures
      assert String.trim(syntax_detail) != ""

      halt_source = """
      :- halt(0).
      test(never, true, true).
      """

      assert {:ok, halt_result} = TestRunner.run(halt_source)
      assert halt_result.status == :failed
      assert halt_result.failure_count == 1
      assert [%{index: 1, file: "main.pl", detail: halt_detail}] = halt_result.failures
      assert halt_detail =~ "halt(0)"
    end

    test "無限ループを含むテストがタイムアウトで強制終了され {:error, :timeout} を返す" do
      infinite_source = """
      test(infinite_loop, (repeat, fail), true).
      """

      assert {:error, :timeout} = TestRunner.run(infinite_source, timeout: 300)
    end

    test "user_error へ無限出力するテストがタイムアウト前に {:error, :output_overflow} で停止する" do
      stderr_flood_source = """
      test(stderr_flood, (
        repeat,
        write(user_error, '0123456789abcdef0123456789abcdef'),
        nl(user_error),
        fail
      ), true).
      """

      started_at = System.monotonic_time(:millisecond)

      assert {:error, :output_overflow} =
               TestRunner.run(stderr_flood_source, max_output_bytes: 4_096, timeout: 3_000)

      elapsed_ms = System.monotonic_time(:millisecond) - started_at
      assert elapsed_ms < 1_500
    end
  end

  defp create_mock_mosatest!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  defp os_process_alive?(os_pid) do
    case System.find_executable("kill") do
      nil ->
        false

      kill_bin ->
        {_out, status} =
          System.cmd(kill_bin, ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)

        status == 0
    end
  end

  defp wait_until(fun, retries \\ 250)
  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, retries) do
    if fun.() do
      true
    else
      receive do
      after
        20 -> wait_until(fun, retries - 1)
      end
    end
  end
end
