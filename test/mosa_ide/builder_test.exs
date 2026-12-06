defmodule MosaIde.BuilderTest do
  use ExUnit.Case, async: true

  alias MosaIde.{Builder, MosaBin}

  describe "validate_output_name/2 の出力ファイル名検証" do
    test "ASCII および日本語の正常なファイル名を許可し前後空白をトリムして返す" do
      assert {:ok, "main"} = Builder.validate_output_name("main")
      assert {:ok, "app_01-v2.bin"} = Builder.validate_output_name("app_01-v2.bin")
      assert {:ok, "こんにちは"} = Builder.validate_output_name("こんにちは")
      assert {:ok, "二乗"} = Builder.validate_output_name("二乗")
      assert {:ok, "アプリ_1-試作.out"} = Builder.validate_output_name("アプリ_1-試作.out")
      assert {:ok, "人々"} = Builder.validate_output_name("人々")
      assert {:ok, "サーバー"} = Builder.validate_output_name("サーバー")

      assert {:ok, "アプリ"} = Builder.validate_output_name("  アプリ\t")
      assert {:ok, "こんにちは"} = Builder.validate_output_name("　こんにちは　")
    end

    test "NFD 入力を NFC に正規化して返す" do
      nfd_name = "か\u3099き\u3099く\u3099け\u3099こ\u3099"
      assert {:ok, "がぎぐげご"} = Builder.validate_output_name(nfd_name)

      nfd_p = "は\u309Aひ\u309Aふ\u309A"
      assert {:ok, "ぱぴぷ"} = Builder.validate_output_name(nfd_p)
    end

    test "文字数・バイト長の上限境界を検証する" do
      max_ascii = String.duplicate("a", 64)
      assert {:ok, ^max_ascii} = Builder.validate_output_name(max_ascii)

      too_long_ascii = String.duplicate("a", 65)
      assert {:error, :invalid_output_name} = Builder.validate_output_name(too_long_ascii)

      # 日本語 64 文字 = UTF-8 192 バイトは許可し、65 文字は拒否する
      max_ja = String.duplicate("あ", 64)
      assert byte_size(max_ja) == 192
      assert {:ok, ^max_ja} = Builder.validate_output_name(max_ja)

      too_long_ja = String.duplicate("あ", 65)
      assert {:error, :invalid_output_name} = Builder.validate_output_name(too_long_ja)
    end

    test "空文字・危険な文字・トラバーサル・制御文字・入力ファイル名衝突を拒否する" do
      invalid_names = [
        "",
        "   ",
        "　　",
        ".hidden",
        ".",
        "..",
        "-o",
        "--help",
        "a..b",
        "main.",
        "アプリ.",
        "dir/app",
        "dir\\app",
        "hello world",
        "こんにちは　世界",
        "app\tname",
        "app\nname",
        "app\rname",
        "app\0name",
        "app\x7Fname",
        "app\u202Eexe",
        "app\u200Bname",
        "app;rm",
        "app$HOME",
        "app`id`",
        "app*glob",
        "app?name",
        "main.pl",
        "MAIN.PL",
        "Main.pl",
        "other.pl",
        "カスタム.PL",
        "\u3099",
        "\u309A",
        "あ\u3099",
        "あ\u309A",
        "あ\u309B",
        "ア・イ",
        "\u3040"
      ]

      for bad_name <- invalid_names do
        assert {:error, :invalid_output_name} = Builder.validate_output_name(bad_name, "main.pl"),
               "expected #{inspect(bad_name)} to be rejected"
      end

      assert {:error, :invalid_output_name} =
               Builder.validate_output_name("custom.pl", "custom.pl")

      assert {:error, :invalid_output_name} =
               Builder.validate_output_name("main.pl", "app.pl")

      assert {:error, :invalid_output_name} =
               Builder.validate_output_name("APP.PL", "app.pl")

      assert {:error, :invalid_output_name} = Builder.validate_output_name(<<0xFF, 0xFE>>)
      assert {:error, :invalid_output_name} = Builder.validate_output_name(nil)
      assert {:error, :invalid_output_name} = Builder.validate_output_name(123)
      assert {:error, :invalid_output_name} = Builder.validate_output_name(:main)
    end
  end

  describe "parse_output/4 の出力パース" do
    test "終了コード 0 かつ空出力の場合は :succeeded を返す" do
      result =
        Builder.parse_output(0, "", "",
          output_name: "こんにちは",
          duration_ms: 42,
          artifact_size: 123_456,
          artifact_sha256: "abcdef",
          artifact_result: :stored
        )

      assert result == %{
               status: :succeeded,
               exit_status: 0,
               duration_ms: 42,
               output_name: "こんにちは",
               artifact_size: 123_456,
               artifact_sha256: "abcdef",
               artifact_result: :stored,
               diagnostics: [],
               diagnostic_count: 0,
               stdout: "",
               stderr: "",
               unmatched_stderr: "",
               raw_output: "",
               summary: "ビルドが完了しました（こんにちは）。"
             }
    end

    test "終了コード 0 で stdout / stderr がある場合は改行を正規化して保持する" do
      result =
        Builder.parse_output(0, "compiling...\r\ndone\r\n", "note: cached\r\n",
          output_name: "main",
          duration_ms: 15
        )

      assert result.status == :succeeded
      assert result.stdout == "compiling...\ndone"
      assert result.stderr == "note: cached"
      assert result.unmatched_stderr == "note: cached"
      assert result.raw_output == "compiling...\ndone\nnote: cached"
    end

    test "終了コード非 0 でソース診断行と mosac 診断行・未抽出行を構造化する" do
      stderr = """
      main.pl:2:1: 予期しないトークン
      /tmp/mosa_ide_build_xyz/main.pl:5: 演算子エラー
      mosac: C++20 のコンパイラが見つかりません
      clang++: fatal error: header not found
      """

      result =
        Builder.parse_output(1, "step 1\n", stderr,
          filename: "main.pl",
          file_path: "/tmp/mosa_ide_build_xyz/main.pl",
          output_name: "hello",
          duration_ms: 90
        )

      assert result.status == :failed
      assert result.exit_status == 1
      assert result.duration_ms == 90
      assert result.output_name == "hello"
      assert result.artifact_size == nil
      assert result.artifact_sha256 == nil
      assert result.artifact_result == nil
      assert result.diagnostic_count == 3

      assert result.diagnostics == [
               %{index: 1, file: "main.pl", detail: "2:1: 予期しないトークン"},
               %{index: 2, file: "main.pl", detail: "5: 演算子エラー"},
               %{index: 3, file: "mosac", detail: "C++20 のコンパイラが見つかりません"}
             ]

      assert result.unmatched_stderr == "clang++: fatal error: header not found"
      assert result.stdout == "step 1"
      assert result.summary == "3 件のビルドエラーまたは診断メッセージがあります。"
    end

    test "stdout 内の偽診断行を diagnostics に誤抽出しない" do
      stdout = "main.pl: fake_from_stdout\nmosac: fake_mosac_error\n"
      stderr = "main.pl: real_compile_error\n"

      result = Builder.parse_output(1, stdout, stderr, filename: "main.pl")

      assert result.status == :failed
      assert result.diagnostic_count == 1
      assert result.diagnostics == [%{index: 1, file: "main.pl", detail: "real_compile_error"}]
      assert result.stdout == "main.pl: fake_from_stdout\nmosac: fake_mosac_error"
      assert result.unmatched_stderr == ""
    end

    test "失敗時の --verbose 進捗・情報メッセージ（日本語・英語）をエラー診断に誤分類せず未抽出 stderr に残す" do
      stderr = """
      mosac: 結ぶ翻訳済みライブラリ: /path/to/libmosa_pl_lists.a
      mosac: 実行: /opt/homebrew/bin/cmake -S src -B build
      mosac: キャッシュを使います: /tmp/work/.mosac-cache/abc
      mosac: linked translated libraries: /path/to/libmosa_pl_lists.a
      mosac: running: /opt/homebrew/bin/cmake --build build
      mosac: using the cache: /tmp/work/.mosac-cache/abc
      mosac: building the runtime library from the bundled source: /tmp/work/.mosac-cache/rt
      mosac: reusing the runtime library built from source: /tmp/work/.mosac-cache/rt
      mosac: CMake の構成に失敗しました（ログ: /tmp/work/.mosac-cache/cmake.log）
      CMake Error: Could not find compiler
      """

      result = Builder.parse_output(1, "", stderr, filename: "main.pl")

      assert result.status == :failed
      assert result.diagnostic_count == 1

      assert result.diagnostics == [
               %{
                 index: 1,
                 file: "mosac",
                 detail: "CMake の構成に失敗しました（ログ: /tmp/work/.mosac-cache/cmake.log）"
               }
             ]

      assert result.unmatched_stderr =~ "mosac: 結ぶ翻訳済みライブラリ:"
      assert result.unmatched_stderr =~ "mosac: 実行:"
      assert result.unmatched_stderr =~ "mosac: running:"
      assert result.unmatched_stderr =~ "CMake Error: Could not find compiler"
      assert result.summary == "1 件のビルドエラーまたは診断メッセージがあります。"
    end

    test "診断行がない非 0 終了時はフォールバック summary を設定し、非 UTF-8 をサニタイズする" do
      stdout = "out_" <> <<0xFF, 0xFE>> <> "\n"
      stderr = "fatal_" <> <<0x80>> <> "\n"

      result = Builder.parse_output(2, stdout, stderr)

      assert result.status == :failed
      assert result.diagnostics == []
      assert result.diagnostic_count == 0
      assert result.summary == "mosac のビルドがエラーで終了しました（終了コード: 2）。"
      assert String.valid?(result.stdout)
      assert String.valid?(result.stderr)
      assert String.valid?(result.unmatched_stderr)
      assert String.valid?(result.raw_output)
      assert result.stdout =~ "\uFFFD"
      assert result.unmatched_stderr =~ "\uFFFD"
      assert is_binary(Jason.encode!(result))
    end
  end

  describe "入力検証とモックバイナリによる異常系・安全性検証" do
    setup do
      token = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
      tmp_dir = Path.join(System.tmp_dir!(), "builder_mock_#{token}")

      File.mkdir!(tmp_dir)

      on_exit(fn ->
        File.rm_rf!(tmp_dir)
      end)

      {:ok, tmp_dir: tmp_dir}
    end

    test "不正な UTF-8・ヌルバイト・不正オプションをバイナリ起動前に拒否する", %{tmp_dir: tmp_dir} do
      valid_bin = create_mock_mosac!(tmp_dir, "ok", ~s(echo "mosa 0.5.2"\nexit 0))

      assert {:error, :invalid_utf8} = Builder.build(<<0xFF, 0xFE>>, mosac_bin: valid_bin)
      assert {:error, :invalid_source} = Builder.build("main.\0", mosac_bin: valid_bin)

      assert {:error, :invalid_options} =
               Builder.build("main.", timeout: 0, mosac_bin: valid_bin)

      assert {:error, :invalid_options} =
               Builder.build("main.", version_timeout: -1, mosac_bin: valid_bin)

      assert {:error, :invalid_options} =
               Builder.build("main.", max_output_bytes: 0, mosac_bin: valid_bin)

      assert {:error, :invalid_options} =
               Builder.build("main.", max_artifact_bytes: 0, mosac_bin: valid_bin)

      assert {:error, :invalid_options} =
               Builder.build("main.", owner: :not_a_pid, mosac_bin: valid_bin)

      assert {:error, :invalid_options} =
               Builder.build("main.", lang: 123, mosac_bin: valid_bin)

      assert {:error, :invalid_options} =
               Builder.build("main.", interactive: "true", mosac_bin: valid_bin)

      assert {:error, :invalid_options} =
               Builder.build("main.", debug: 1, mosac_bin: valid_bin)

      assert {:error, :invalid_options} =
               Builder.build("main.", verbose: :yes, mosac_bin: valid_bin)

      assert {:error, :invalid_options} =
               Builder.build("main.", on_artifact: fn _path -> :ok end, mosac_bin: valid_bin)

      assert {:error, :invalid_mosac_bin} =
               Builder.build("main.", mosac_bin: :invalid)

      assert {:error, :invalid_output_name} =
               Builder.build("main.", output_name: "../evil", mosac_bin: valid_bin)

      assert {:error, :invalid_output_name} =
               Builder.build("main.", output_name: "main.pl", mosac_bin: valid_bin)

      for bad_filename <- ["../evil.pl", "sub/main.pl", "main.txt", "-flag.pl", ".pl", "..pl"] do
        assert {:error, :invalid_options} =
                 Builder.build("main.", filename: bad_filename, mosac_bin: valid_bin)
      end
    end

    test "オプション引き渡し・on_artifact 呼び出し・SHA-256 算出・作業ディレクトリ削除を検証する", %{
      tmp_dir: tmp_dir
    } do
      args_file = Path.join(tmp_dir, "captured_args")
      dir_file = Path.join(tmp_dir, "captured_dir")
      tmp_env_file = Path.join(tmp_dir, "captured_tmp_env")
      payload = "MOCK_NATIVE_BINARY_PAYLOAD_123456"

      expected_sha256 =
        :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)

      mock_bin =
        create_mock_mosac!(
          tmp_dir,
          "build_ok",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          pwd -P > "#{dir_file}"
          printf "%s\\n%s\\n%s\\n" \
            "$(cd "$TMPDIR" && pwd -P)" \
            "$(cd "$TMP" && pwd -P)" \
            "$(cd "$TEMP" && pwd -P)" > "#{tmp_env_file}"
          printf "%s\\n" "$@" > "#{args_file}"
          out_name=""
          while [ $# -gt 0 ]; do
            if [ "$1" = "-o" ]; then
              shift
              out_name="$1"
            fi
            shift
          done
          mkdir -p .mosac-cache
          printf "cached_cpp" > .mosac-cache/main.cpp
          printf "#{payload}" > "$out_name"
          chmod +x "$out_name"
          printf "build stdout log\\n"
          exit 0
          """
        )

      assert {:ok, result} =
               Builder.build(":- initialization(main, main).\nmain :- nl.",
                 mosac_bin: mock_bin,
                 output_name: "こんにちは",
                 interactive: true,
                 debug: true,
                 verbose: true,
                 on_artifact: fn artifact_path, metadata ->
                   assert File.regular?(artifact_path)
                   assert File.read!(artifact_path) == payload
                   assert metadata.output_name == "こんにちは"
                   assert metadata.size == byte_size(payload)
                   assert metadata.sha256 == expected_sha256
                   assert metadata.interactive? == true
                   assert metadata.debug? == true
                   assert metadata.verbose? == true
                   {:ok, {:stored_token, "tok_123"}}
                 end
               )

      assert result.status == :succeeded
      assert result.output_name == "こんにちは"
      assert result.artifact_size == byte_size(payload)
      assert result.artifact_sha256 == expected_sha256
      assert result.artifact_result == {:stored_token, "tok_123"}
      assert result.stdout == "build stdout log"
      assert result.summary == "ビルドが完了しました（こんにちは）。"

      captured_args = args_file |> File.read!() |> String.split("\n", trim: true)

      assert captured_args == [
               "build",
               "main.pl",
               "-o",
               "こんにちは",
               "--interactive",
               "--debug",
               "--verbose"
             ]

      recorded_work_dir = dir_file |> File.read!() |> String.trim()
      assert Path.basename(recorded_work_dir) =~ ~r/^mosa_ide_build_/

      captured_tmp_envs = tmp_env_file |> File.read!() |> String.split("\n", trim: true)

      # macOS の /var -> /private/var 差を含めて pwd -P の正規化済みフルパス完全一致を検証する
      assert captured_tmp_envs == [recorded_work_dir, recorded_work_dir, recorded_work_dir]

      assert wait_until(fn -> not File.exists?(recorded_work_dir) end)
    end

    test "タイムアウト時に子孫プロセスを含めて SIGKILL 強制終了し作業ディレクトリを削除する", %{
      tmp_dir: tmp_dir
    } do
      parent_pid_file = Path.join(tmp_dir, "parent_pid")
      child_pid_file = Path.join(tmp_dir, "child_pid")
      dir_file = Path.join(tmp_dir, "timeout_dir")

      hang_tree_bin =
        create_mock_mosac!(
          tmp_dir,
          "hang_tree",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          pwd > "#{dir_file}"
          sleep 30 &
          child_pid=$!
          echo "$$" > "#{parent_pid_file}"
          echo "$child_pid" > "#{child_pid_file}"
          wait
          """
        )

      assert {:error, :timeout} =
               Builder.build("main.", mosac_bin: hang_tree_bin, timeout: 400)

      assert File.regular?(parent_pid_file)
      assert File.regular?(child_pid_file)

      parent_pid = parent_pid_file |> File.read!() |> String.trim() |> String.to_integer()
      child_pid = child_pid_file |> File.read!() |> String.trim() |> String.to_integer()
      recorded_work_dir = dir_file |> File.read!() |> String.trim()

      assert wait_until(fn -> not os_process_alive?(parent_pid) end)
      assert wait_until(fn -> not os_process_alive?(child_pid) end)
      assert wait_until(fn -> not File.exists?(recorded_work_dir) end)
    end

    test ":owner プロセスが :normal 終了した場合に子孫プロセスを含めて即座に中断・清掃する", %{
      tmp_dir: tmp_dir
    } do
      parent_pid_file = Path.join(tmp_dir, "owner_parent_pid")
      child_pid_file = Path.join(tmp_dir, "owner_child_pid")
      dir_file = Path.join(tmp_dir, "owner_dir")

      owner_hang_bin =
        create_mock_mosac!(
          tmp_dir,
          "owner_hang",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          pwd > "#{dir_file}"
          sleep 30 &
          child_pid=$!
          echo "$$" > "#{parent_pid_file}"
          echo "$child_pid" > "#{child_pid_file}"
          wait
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
            Builder.build("main.",
              mosac_bin: owner_hang_bin,
              owner: owner_pid,
              timeout: 10_000
            )

          send(test_pid, {:builder_result, res})
        end)

      assert wait_until(fn ->
               File.regular?(parent_pid_file) and File.regular?(child_pid_file) and
                 File.regular?(dir_file)
             end)

      parent_pid = parent_pid_file |> File.read!() |> String.trim() |> String.to_integer()
      child_pid = child_pid_file |> File.read!() |> String.trim() |> String.to_integer()
      recorded_work_dir = dir_file |> File.read!() |> String.trim()

      assert os_process_alive?(parent_pid)
      assert os_process_alive?(child_pid)
      assert File.dir?(recorded_work_dir)

      send(owner_pid, :stop)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner_pid, :normal}, 2_000
      assert_receive {:builder_result, {:error, :cancelled}}, 2_000
      assert_receive {:DOWN, ^caller_ref, :process, ^caller_pid, :normal}, 2_000

      assert wait_until(fn -> not os_process_alive?(parent_pid) end)
      assert wait_until(fn -> not os_process_alive?(child_pid) end)
      assert wait_until(fn -> not File.exists?(recorded_work_dir) end)
    end

    test "stdout / stderr の出力サイズ上限超過で :output_overflow を返す", %{tmp_dir: tmp_dir} do
      flood_stdout_bin =
        create_mock_mosac!(
          tmp_dir,
          "flood_stdout",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          while :; do
            printf "0123456789abcdef0123456789abcdef\\n"
          done
          """
        )

      assert {:error, :output_overflow} =
               Builder.build("main.",
                 mosac_bin: flood_stdout_bin,
                 max_output_bytes: 512,
                 timeout: 3_000
               )

      flood_stderr_bin =
        create_mock_mosac!(
          tmp_dir,
          "flood_stderr",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          while :; do
            printf "0123456789abcdef0123456789abcdef\\n" >&2
          done
          """
        )

      assert {:error, :output_overflow} =
               Builder.build("main.",
                 mosac_bin: flood_stderr_bin,
                 max_output_bytes: 512,
                 timeout: 3_000
               )
    end

    test "成果物サイズ超過・未生成・シンボリックリンク・空ファイルを適切にエラー検知する", %{
      tmp_dir: tmp_dir
    } do
      large_bin =
        create_mock_mosac!(
          tmp_dir,
          "large_artifact",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          printf "0123456789abcdef" > main
          exit 0
          """
        )

      assert {:error, {:artifact_too_large, 16, 10}} =
               Builder.build("main.", mosac_bin: large_bin, max_artifact_bytes: 10)

      missing_bin =
        create_mock_mosac!(
          tmp_dir,
          "missing_artifact",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          exit 0
          """
        )

      assert {:error, :artifact_missing} = Builder.build("main.", mosac_bin: missing_bin)

      symlink_bin =
        create_mock_mosac!(
          tmp_dir,
          "symlink_artifact",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          ln -s /etc/hosts main
          exit 0
          """
        )

      assert {:error, :artifact_missing} = Builder.build("main.", mosac_bin: symlink_bin)

      empty_bin =
        create_mock_mosac!(
          tmp_dir,
          "empty_artifact",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          : > main
          exit 0
          """
        )

      assert {:error, :artifact_missing} = Builder.build("main.", mosac_bin: empty_bin)
    end

    test "on_artifact コールバックがエラーや例外を返した場合にエラーを返し一時ディレクトリを削除する", %{
      tmp_dir: tmp_dir
    } do
      dir_file = Path.join(tmp_dir, "cb_dir")

      ok_bin =
        create_mock_mosac!(
          tmp_dir,
          "cb_ok",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          pwd > "#{dir_file}"
          printf "ELF_DATA" > main
          exit 0
          """
        )

      assert {:error, {:artifact_callback_failed, :store_full}} =
               Builder.build("main.",
                 mosac_bin: ok_bin,
                 on_artifact: fn _path, _meta -> {:error, :store_full} end
               )

      assert {:error, {:artifact_callback_failed, %RuntimeError{message: "boom"}}} =
               Builder.build("main.",
                 mosac_bin: ok_bin,
                 on_artifact: fn _path, _meta -> raise "boom" end
               )

      recorded_work_dir = dir_file |> File.read!() |> String.trim()
      assert wait_until(fn -> not File.exists?(recorded_work_dir) end)
    end

    test "on_artifact 実行中に :owner が終了した場合は on_artifact_cancel を呼んで :cancelled を返す",
         %{tmp_dir: tmp_dir} do
      ok_bin =
        create_mock_mosac!(
          tmp_dir,
          "cb_cancel",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          printf "ELF_DATA" > main
          exit 0
          """
        )

      {owner_pid, owner_ref} =
        spawn_monitor(fn ->
          receive do
            :stop -> :ok
          end
        end)

      test_pid = self()

      assert {:error, :cancelled} =
               Builder.build("main.",
                 mosac_bin: ok_bin,
                 owner: owner_pid,
                 on_artifact: fn _path, _meta ->
                   send(owner_pid, :stop)
                   true = wait_until(fn -> not Process.alive?(owner_pid) end)
                   {:ok, {:stored_token, "orphan_tok"}}
                 end,
                 on_artifact_cancel: fn artifact_result ->
                   send(test_pid, {:rolled_back, artifact_result})
                 end
               )

      assert_receive {:DOWN, ^owner_ref, :process, ^owner_pid, :normal}, 2_000
      assert_receive {:rolled_back, {:stored_token, "orphan_tok"}}, 2_000

      assert {:error, :invalid_options} =
               Builder.build("main.",
                 mosac_bin: ok_bin,
                 on_artifact_cancel: :not_a_fun
               )
    end

    test "非対応バージョン（mosa 0.4.0）およびバージョン確認タイムアウトを検出する", %{tmp_dir: tmp_dir} do
      old_ver_bin =
        create_mock_mosac!(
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
               Builder.build("main.", mosac_bin: old_ver_bin)

      hang_ver_bin =
        create_mock_mosac!(
          tmp_dir,
          "hang_ver",
          """
          if [ "$1" = "--version" ]; then
            exec sleep 30
          fi
          exit 0
          """
        )

      assert {:error, :version_check_timeout} =
               Builder.build("main.", mosac_bin: hang_ver_bin, version_timeout: 250)
    end
  end

  describe "実 mosac バイナリ連携" do
    @describetag :requires_mosac

    setup do
      case MosaBin.resolve_mosac() do
        {:ok, mosac_bin} ->
          {:ok, mosac_bin: mosac_bin}

        {:error, reason} ->
          flunk("""
          mosac バイナリを解決できませんでした（理由: #{inspect(reason)}）。
          環境変数 MOSAC_BIN_PATH または MOSA_BIN_PATH を確認してください。
          """)
      end
    end

    test "Prolog コードからネイティブ実行ファイルをビルドして実行出力を得られる" do
      source = """
      :- initialization(main, main).

      main :- write('hello_mosac'), nl.
      """

      assert {:ok, result} =
               Builder.build(source,
                 on_artifact: fn artifact_path, metadata ->
                   assert File.regular?(artifact_path)
                   assert metadata.output_name == "main"
                   {out, 0} = System.cmd(artifact_path, [], stderr_to_stdout: true)
                   {:ok, out}
                 end
               )

      assert result.status == :succeeded
      assert result.exit_status == 0
      assert result.output_name == "main"
      assert result.artifact_size > 0
      assert is_binary(result.artifact_sha256) and byte_size(result.artifact_sha256) == 64
      assert result.artifact_result == "hello_mosac\n"
    end

    test "日本語出力ファイル名および NFD 入力を NFC 正規化してネイティブ実行ファイルをビルド・実行できる" do
      source = """
      :- initialization(main, main).

      main :- write('こんにちは世界'), nl.
      """

      assert {:ok, result} =
               Builder.build(source,
                 output_name: "こんにちは",
                 on_artifact: fn artifact_path, metadata ->
                   assert Path.basename(artifact_path) == "こんにちは"
                   assert metadata.output_name == "こんにちは"
                   {out, 0} = System.cmd(artifact_path, [], stderr_to_stdout: true)
                   {:ok, out}
                 end
               )

      assert result.status == :succeeded
      assert result.output_name == "こんにちは"
      assert result.artifact_result == "こんにちは世界\n"

      # NFD 入力（"か\u3099" -> "が"）でも NFC 正規化後にビルド・実行できること
      assert {:ok, nfd_result} =
               Builder.build(source,
                 output_name: "か\u3099",
                 on_artifact: fn artifact_path, metadata ->
                   assert metadata.output_name == "が"
                   {out, 0} = System.cmd(artifact_path, [], stderr_to_stdout: true)
                   {:ok, out}
                 end
               )

      assert nfd_result.status == :succeeded
      assert nfd_result.output_name == "が"
      assert nfd_result.artifact_result == "こんにちは世界\n"
    end

    test "--interactive・--debug・--verbose オプション付きでビルドが成功する" do
      interactive_source = """
      greet(hello).
      """

      assert {:ok, interactive_result} =
               Builder.build(interactive_source,
                 output_name: "interactive_app",
                 interactive: true,
                 debug: true,
                 verbose: true,
                 on_artifact: fn artifact_path, metadata ->
                   assert File.regular?(artifact_path)
                   assert metadata.interactive? == true
                   assert metadata.debug? == true
                   assert metadata.verbose? == true
                   {:ok, :verified}
                 end
               )

      assert interactive_result.status == :succeeded
      assert interactive_result.artifact_result == :verified
      assert interactive_result.artifact_size > 0
      assert interactive_result.raw_output != ""
    end

    test "構文エラーを含むコードでは :failed と診断情報を返す" do
      broken_source = """
      :- initialization(main, main).
      broken(a, b
      """

      assert {:ok, result} = Builder.build(broken_source, output_name: "broken")
      assert result.status == :failed
      assert result.exit_status != 0
      assert result.artifact_size == nil
      assert result.artifact_sha256 == nil
      assert result.diagnostic_count >= 1
      assert result.diagnostics != []
    end
  end

  defp create_mock_mosac!(dir, name, body) do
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
