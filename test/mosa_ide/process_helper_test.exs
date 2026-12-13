defmodule MosaIde.ProcessHelperTest do
  use ExUnit.Case, async: true

  import Bitwise
  import ExUnit.CaptureLog

  alias MosaIde.ProcessHelper

  describe "supported_version?/1" do
    test "mosa 0.5.x 系のみ true を返し、境界ケースや非対応バージョンは false を返す" do
      assert ProcessHelper.supported_version?("mosa 0.5.0")
      assert ProcessHelper.supported_version?("mosa 0.5.2")
      assert ProcessHelper.supported_version?("mosa 0.5.12 (darwin-arm64)")

      refute ProcessHelper.supported_version?("mosa 0.4.9")
      refute ProcessHelper.supported_version?("mosa 0.6.0")
      refute ProcessHelper.supported_version?("mosa 0.50.0")
      refute ProcessHelper.supported_version?(" mosa 0.5.2")
      refute ProcessHelper.supported_version?("mosa 0.5.")
      refute ProcessHelper.supported_version?("")
    end
  end

  describe "create_temp_dir/1" do
    test "乱数トークン付き・0o700 の一意なディレクトリを排他作成できる" do
      assert {:ok, dir1} = ProcessHelper.create_temp_dir("mosa_helper_test")
      assert {:ok, dir2} = ProcessHelper.create_temp_dir("mosa_helper_test")

      on_exit(fn ->
        File.rm_rf!(dir1)
        File.rm_rf!(dir2)
      end)

      assert dir1 != dir2
      assert File.dir?(dir1)
      assert File.dir?(dir2)
      assert Path.basename(dir1) =~ ~r/^mosa_helper_test_[A-Za-z0-9_-]{16}$/
      assert {:ok, %File.Stat{mode: mode}} = File.stat(dir1)
      assert band(mode, 0o777) == 0o700
    end

    test "ディレクトリ作成に失敗した場合は {:error, {:work_dir_error, reason}} を返す" do
      assert {:error, {:work_dir_error, :enoent}} =
               ProcessHelper.create_temp_dir("nonexistent_parent_dir/mosa_helper_test")
    end
  end

  describe "入力検証ヘルパー" do
    test "validate_source_code/1 が有効な UTF-8 を許可し、不正 UTF-8 とヌルバイトを拒否する" do
      assert :ok == ProcessHelper.validate_source_code("")
      assert :ok == ProcessHelper.validate_source_code("挨拶(こんにちは).\n")
      assert {:error, :invalid_utf8} = ProcessHelper.validate_source_code(<<0xFF, 0xFE>>)
      assert {:error, :invalid_source} = ProcessHelper.validate_source_code("a(1).\0")
    end

    test "validate_owner/1 が nil と PID のみ許可する" do
      pid = self()
      assert {:ok, nil} == ProcessHelper.validate_owner(nil)
      assert {:ok, ^pid} = ProcessHelper.validate_owner(pid)
      assert {:error, :invalid_options} = ProcessHelper.validate_owner(:not_a_pid)
      assert {:error, :invalid_options} = ProcessHelper.validate_owner("pid")
    end

    test "validate_lang/1 が有効な文字列のみ許可し、ヌルバイト・不正 UTF-8・非文字列を拒否する" do
      assert {:ok, "ja_JP.UTF-8"} = ProcessHelper.validate_lang("ja_JP.UTF-8")
      assert {:ok, "C"} = ProcessHelper.validate_lang("C")
      assert {:error, :invalid_options} = ProcessHelper.validate_lang("ja_JP.UTF-8\0")
      assert {:error, :invalid_options} = ProcessHelper.validate_lang(<<0xFF, 0xFE>>)
      assert {:error, :invalid_options} = ProcessHelper.validate_lang(:ja_jp)
      assert {:error, :invalid_options} = ProcessHelper.validate_lang(nil)
    end

    test "fetch_pos_integer/3 が正の整数と既定値を返し、0 以下や非整数を拒否する" do
      assert {:ok, 500} = ProcessHelper.fetch_pos_integer([], :timeout, 500)
      assert {:ok, 1_000} = ProcessHelper.fetch_pos_integer([timeout: 1_000], :timeout, 500)

      assert {:error, :invalid_options} =
               ProcessHelper.fetch_pos_integer([timeout: 0], :timeout, 500)

      assert {:error, :invalid_options} =
               ProcessHelper.fetch_pos_integer([timeout: -1], :timeout, 500)

      assert {:error, :invalid_options} =
               ProcessHelper.fetch_pos_integer([timeout: nil], :timeout, 500)

      assert {:error, :invalid_options} =
               ProcessHelper.fetch_pos_integer([timeout: "10"], :timeout, 500)
    end

    test "validate_pl_filename/1 が安全な .pl ファイル名のみ許可し、不正名を拒否する" do
      assert {:ok, "main.pl"} == ProcessHelper.validate_pl_filename("main.pl")
      assert {:ok, "テスト_1.pl"} == ProcessHelper.validate_pl_filename("テスト_1.pl")

      for invalid <- [
            "",
            ".pl",
            "..pl",
            "main.PL",
            "main.txt",
            "-main.pl",
            "../main.pl",
            "dir/main.pl",
            "dir\\main.pl",
            "main\n.pl",
            "main\0.pl",
            :main,
            nil
          ] do
        assert {:error, :invalid_options} == ProcessHelper.validate_pl_filename(invalid)
      end
    end
  end

  describe "ファイル読み込み・ハッシュ算出ヘルパー" do
    test "compute_file_sha256/1 が SHA-256 を小文字 16 進で算出し、欠損ファイルはエラーを返す" do
      assert {:ok, tmp_dir} = ProcessHelper.create_temp_dir("mosa_helper_sha")
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      file_path = Path.join(tmp_dir, "sample.bin")
      File.write!(file_path, "hello mosa\n")

      expected =
        :crypto.hash(:sha256, "hello mosa\n")
        |> Base.encode16(case: :lower)

      assert {:ok, ^expected} = ProcessHelper.compute_file_sha256(file_path)

      empty_path = Path.join(tmp_dir, "empty.bin")
      File.write!(empty_path, "")

      expected_empty =
        :crypto.hash(:sha256, "")
        |> Base.encode16(case: :lower)

      assert {:ok, ^expected_empty} = ProcessHelper.compute_file_sha256(empty_path)

      missing_path = Path.join(tmp_dir, "missing.bin")

      assert {:error, {:read_artifact_failed, :enoent}} =
               ProcessHelper.compute_file_sha256(missing_path)
    end

    test "read_bounded_file/2 が上限境界・欠損・負数上限・ディレクトリ指定を適切に処理する" do
      assert {:ok, tmp_dir} = ProcessHelper.create_temp_dir("mosa_helper_read")
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      file_path = Path.join(tmp_dir, "stderr.log")
      File.write!(file_path, "12345")

      assert {:ok, "12345"} == ProcessHelper.read_bounded_file(file_path, 5)
      assert {:ok, "12345"} == ProcessHelper.read_bounded_file(file_path, 10)
      assert {:error, :output_overflow} == ProcessHelper.read_bounded_file(file_path, 4)
      assert {:error, :output_overflow} == ProcessHelper.read_bounded_file(file_path, -1)

      empty_path = Path.join(tmp_dir, "empty.log")
      File.write!(empty_path, "")
      assert {:ok, ""} == ProcessHelper.read_bounded_file(empty_path, 0)

      missing_path = Path.join(tmp_dir, "not_found.log")
      assert {:ok, ""} == ProcessHelper.read_bounded_file(missing_path, 16)

      assert {:error, {:read_stderr_failed, :eisdir}} ==
               ProcessHelper.read_bounded_file(tmp_dir, 16)
    end
  end

  describe "Port 制御ヘルパー" do
    test "期限切れなら受信済みの出力・正常終了通知があっても成功扱いしない" do
      assert {:ok, port} =
               ProcessHelper.safe_open_port("/bin/sh", [
                 :binary,
                 :exit_status,
                 args: ["-c", "printf ok"]
               ])

      # 先に終了を待って出力と終了通知を両方メールボックスに残す。
      ref = Port.monitor(port)
      assert_receive {:DOWN, ^ref, :port, ^port, _}, 2_000
      watcher = %{caller_ref: make_ref(), owner_ref: nil}
      deadline = System.monotonic_time(:millisecond) - 1

      assert {:error, :timeout} =
               ProcessHelper.collect_port_output(port, nil, deadline, 1024, watcher)
    end

    test "safe_open_port/2 が起動失敗や不正引数を {:error, {:spawn_failed, _}} へ正規化する" do
      assert {:error, {:spawn_failed, :enoent}} =
               ProcessHelper.safe_open_port("/nonexistent/mosa_helper_bin", [:binary])

      assert {:error, {:spawn_failed, _reason}} =
               ProcessHelper.safe_open_port("/bin/sh", [:binary, args: ["bad\0arg"]])
    end

    test "fetch_os_pid/1・force_stop_port/2・safe_close_port/1 が安全にプロセス停止と重複クローズ抑止を行う" do
      sh_bin = System.find_executable("sh")
      assert is_binary(sh_bin)

      assert {:ok, port} =
               ProcessHelper.safe_open_port(sh_bin, [
                 :binary,
                 :exit_status,
                 args: ["-c", "exec sleep 30"]
               ])

      os_pid = ProcessHelper.fetch_os_pid(port)
      assert is_integer(os_pid) and os_pid > 0
      assert os_process_alive?(os_pid)

      assert :ok == ProcessHelper.force_stop_port(port, os_pid)
      assert Port.info(port) == nil
      assert ProcessHelper.fetch_os_pid(port) == nil
      assert wait_until(fn -> not os_process_alive?(os_pid) end)

      # 閉じたポートや nil に対する再呼び出しでも例外を出さず :ok を返すこと
      assert :ok == ProcessHelper.force_stop_port(port, os_pid)
      assert :ok == ProcessHelper.safe_close_port(port)
      assert :ok == ProcessHelper.force_stop_port(nil, nil)
      assert :ok == ProcessHelper.safe_close_port(nil)
    end

    test "send_port_command/2 が稼働ポートへ送信し、閉じたポートや nil に対して {:error, :not_running} を返す" do
      cat_bin = System.find_executable("cat")
      assert is_binary(cat_bin)

      assert {:ok, port} = ProcessHelper.safe_open_port(cat_bin, [:binary, :stderr_to_stdout])
      assert :ok == ProcessHelper.send_port_command(port, "hello\n")

      assert :ok == ProcessHelper.safe_close_port(port)
      assert {:error, :not_running} == ProcessHelper.send_port_command(port, "hello\n")
      assert {:error, :not_running} == ProcessHelper.send_port_command(nil, "hello\n")
    end

    test "force_stop_port_tree/2 が親プロセスと子孫プロセスを一括停止し、閉じたポートや nil でも安全に :ok を返す" do
      sh_bin = System.find_executable("sh")
      assert is_binary(sh_bin)

      assert {:ok, port} =
               ProcessHelper.safe_open_port(sh_bin, [
                 :binary,
                 :exit_status,
                 args: ["-c", "sleep 30 & echo $!; wait"]
               ])

      parent_os_pid = ProcessHelper.fetch_os_pid(port)
      assert is_integer(parent_os_pid) and parent_os_pid > 0

      child_os_pid = receive_pid_line(port)
      assert is_integer(child_os_pid) and child_os_pid > 0
      assert os_process_alive?(parent_os_pid)
      assert os_process_alive?(child_os_pid)

      assert :ok == ProcessHelper.force_stop_port_tree(port, parent_os_pid)
      assert Port.info(port) == nil
      assert wait_until(fn -> not os_process_alive?(parent_os_pid) end)
      assert wait_until(fn -> not os_process_alive?(child_os_pid) end)

      # 閉じたポートや nil に対する再呼び出しでも安全に :ok を返すこと
      assert :ok == ProcessHelper.force_stop_port_tree(port, parent_os_pid)
      assert :ok == ProcessHelper.force_stop_port_tree(nil, nil)
    end

    test "force_stop_port_tree/2 が親→子→孫の 3 階層ツリーを親先頭順（pre-order）で停止し、親の wait 復帰後処理を抑止する" do
      sh_bin = System.find_executable("sh")
      assert is_binary(sh_bin)

      assert {:ok, tmp_dir} = ProcessHelper.create_temp_dir("mosa_helper_tree")
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      marker_file = Path.join(tmp_dir, "parent_resumed_after_child")

      script = """
      sh -c 'sleep 30 & echo "GRANDCHILD:$!"; wait' &
      child_pid=$!
      echo "CHILD:$child_pid"
      wait "$child_pid"
      printf "resumed" > "#{marker_file}"
      """

      assert {:ok, port} =
               ProcessHelper.safe_open_port(sh_bin, [
                 :binary,
                 :exit_status,
                 args: ["-c", script]
               ])

      parent_os_pid = ProcessHelper.fetch_os_pid(port)
      assert is_integer(parent_os_pid) and parent_os_pid > 0

      %{child: child_os_pid, grandchild: grandchild_os_pid} = receive_tree_pids(port)
      assert os_process_alive?(parent_os_pid)
      assert os_process_alive?(child_os_pid)
      assert os_process_alive?(grandchild_os_pid)

      assert :ok == ProcessHelper.force_stop_port_tree(port, parent_os_pid)
      assert Port.info(port) == nil
      assert wait_until(fn -> not os_process_alive?(parent_os_pid) end)
      assert wait_until(fn -> not os_process_alive?(child_os_pid) end)
      assert wait_until(fn -> not os_process_alive?(grandchild_os_pid) end)

      # 親が子より先に SIGKILL されるため、子終了後の wait 復帰処理は実行されない
      refute File.exists?(marker_file)
    end
  end

  describe "隔離ワーカー実行ヘルパー" do
    test "Supervisor が開始前に停止していても呼び出し元を終了させない" do
      {:ok, supervisor} = Task.Supervisor.start_link()
      :ok = Supervisor.stop(supervisor)

      assert {:error, {:worker_crashed, {:noproc, _}}} =
               ProcessHelper.run_in_isolated_worker(
                 [supervisor: supervisor, temp_prefix: "mosa_helper", crash_tag: :worker_crashed],
                 fn _, _ -> flunk("停止後のワーカーが実行された") end
               )
    end

    test "run_in_isolated_worker/2 が専用一時ディレクトリを自動回収し、異常終了を crash_tag へ正規化する" do
      parent = self()

      result =
        ProcessHelper.run_in_isolated_worker(
          [temp_prefix: "mosa_helper_worker", crash_tag: :worker_crashed],
          fn work_dir, watcher ->
            send(parent, {:work_dir, work_dir, self()})
            assert self() in Task.Supervisor.children(MosaIde.WorkerSupervisor)
            assert File.dir?(work_dir)
            assert :ok == ProcessHelper.check_watched_alive(watcher)
            {:ok, :completed}
          end
        )

      assert {:ok, :completed} == result
      assert_receive {:work_dir, work_dir, _worker_pid}
      refute File.exists?(work_dir)

      capture_log(fn ->
        assert {:error, {:worker_crashed, :forced_crash}} ==
                 ProcessHelper.run_in_isolated_worker(
                   [temp_prefix: "mosa_helper_worker", crash_tag: :worker_crashed],
                   fn _work_dir, _watcher -> exit(:forced_crash) end
                 )
      end)
    end

    test "run_in_isolated_worker/2 は Supervisor シャットダウン時に外部プロセスと一時ディレクトリを確実に回収する" do
      {:ok, test_sup} = Task.Supervisor.start_link()
      sh_bin = System.find_executable("sh")
      assert is_binary(sh_bin)

      parent = self()

      caller_task =
        Task.async(fn ->
          ProcessHelper.run_in_isolated_worker(
            [
              supervisor: test_sup,
              temp_prefix: "mosa_helper_shutdown",
              crash_tag: :worker_crashed
            ],
            fn work_dir, watcher ->
              {:ok, port} =
                ProcessHelper.safe_open_port(sh_bin, [
                  :binary,
                  :exit_status,
                  cd: String.to_charlist(work_dir),
                  args: ["-c", "exec sleep 30"]
                ])

              os_pid = ProcessHelper.fetch_os_pid(port)
              send(parent, {:started, work_dir, os_pid})

              deadline = System.monotonic_time(:millisecond) + 10_000

              ProcessHelper.collect_port_output(port, os_pid, deadline, 65_536, watcher,
                timeout_reason: :timeout
              )
            end
          )
        end)

      assert_receive {:started, work_dir, os_pid}, 2_000
      assert File.dir?(work_dir)
      assert os_process_alive?(os_pid)

      assert :ok == Supervisor.stop(test_sup, :normal)
      assert {:error, :cancelled} == Task.await(caller_task, 5_000)
      assert wait_until(fn -> not os_process_alive?(os_pid) end)
      refute File.exists?(work_dir)
    end

    test "run_in_isolated_worker/2 が :owner プロセスの停止を check_watched_alive/1 で検知する" do
      {owner_pid, owner_ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner_pid, :normal}

      assert {:error, :cancelled} ==
               ProcessHelper.run_in_isolated_worker(
                 [
                   owner: owner_pid,
                   temp_prefix: "mosa_helper_worker",
                   crash_tag: :worker_crashed
                 ],
                 fn _work_dir, _watcher -> {:ok, :should_not_run} end
               )
    end
  end

  describe "文字列・バイナリ・consult 応答整形ヘルパー" do
    test "sanitize_utf8/1・binary_starts_with?/2・binary_ends_with?/2 が正しく動作する" do
      assert ProcessHelper.sanitize_utf8("日本語 OK") == "日本語 OK"
      assert ProcessHelper.sanitize_utf8(<<"abc", 0xFF, 0xFE, "def">>) == "abc\uFFFDdef"

      assert ProcessHelper.binary_starts_with?(<<"trace, (", 0xE8, 0xA6>>, "trace, (")
      refute ProcessHelper.binary_starts_with?("tr", "trace")
      assert ProcessHelper.binary_ends_with?("hello\n?- ", "?- ")
      refute ProcessHelper.binary_ends_with?("?", "?- ")
    end

    test "format_consult_reply/1 が成功出力（改行あり・なし）と失敗メッセージを正しく整形する" do
      assert {:ok, ""} == ProcessHelper.format_consult_reply("true.")
      assert {:ok, "loaded"} == ProcessHelper.format_consult_reply("loaded\ntrue.")
      assert {:ok, "inline"} == ProcessHelper.format_consult_reply("inlinetrue.")

      assert {:error, {:consult_failed, "コードの読み込みに失敗しました。"}} ==
               ProcessHelper.format_consult_reply("false.")

      assert {:error, {:consult_failed, "syntax error"}} ==
               ProcessHelper.format_consult_reply("syntax error\nfalse.")

      assert {:error, {:consult_failed, "コードの読み込みに失敗しました。"}} ==
               ProcessHelper.format_consult_reply("   \nfalse.")

      assert {:error, {:consult_failed, "unknown error"}} ==
               ProcessHelper.format_consult_reply("unknown error")
    end
  end

  describe "mosa 起動検証・作業ディレクトリ・safe_call ヘルパー" do
    test "resolve_mosa_bin/1 と prepare_work_dir/2 がオプション検証と一時ディレクトリ管理を行う" do
      assert {:ok, tmp_dir} = ProcessHelper.create_temp_dir("mosa_helper_opts")
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      fake_bin = Path.join(tmp_dir, "mosa")
      File.write!(fake_bin, "#!/bin/sh\necho 'mosa 0.5.2'\n")
      File.chmod!(fake_bin, 0o755)

      assert {:ok, ^fake_bin} = ProcessHelper.resolve_mosa_bin(mosa_bin: fake_bin)
      assert {:error, :invalid_mosa_bin} = ProcessHelper.resolve_mosa_bin(mosa_bin: 123)

      assert {:ok, auto_dir, true} = ProcessHelper.prepare_work_dir([], "mosa_helper_wd")
      on_exit(fn -> File.rm_rf!(auto_dir) end)
      assert File.dir?(auto_dir)

      assert {:ok, ^tmp_dir, false} =
               ProcessHelper.prepare_work_dir([work_dir: tmp_dir], "mosa_helper_wd")

      missing_dir = Path.join(tmp_dir, "missing")

      assert {:error, {:invalid_work_dir, ^missing_dir}} =
               ProcessHelper.prepare_work_dir([work_dir: missing_dir], "mosa_helper_wd")

      assert {:error, :invalid_options} =
               ProcessHelper.prepare_work_dir([work_dir: ""], "mosa_helper_wd")
    end

    test "verify_mosa_version/2 と open_mosa_port/2 が正常起動・異常系を適切にハンドリングする" do
      assert {:ok, tmp_dir} = ProcessHelper.create_temp_dir("mosa_helper_boot")
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      ok_bin = Path.join(tmp_dir, "ok_mosa")

      File.write!(ok_bin, """
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        echo "mosa 0.5.2"
        exit 0
      fi
      printf '?- '
      exec sleep 30
      """)

      File.chmod!(ok_bin, 0o755)

      deadline = System.monotonic_time(:millisecond) + 3_000
      assert :ok == ProcessHelper.verify_mosa_version(ok_bin, deadline)

      assert {:ok, port, os_pid} =
               ProcessHelper.open_mosa_port(
                 %{mosa_bin: ok_bin, lang: "C", heap_max_mib: 64, work_dir: tmp_dir},
                 deadline
               )

      assert is_port(port)
      assert is_integer(os_pid)
      assert :ok == ProcessHelper.force_stop_port(port, os_pid)

      bad_ver_bin = Path.join(tmp_dir, "bad_ver_mosa")
      File.write!(bad_ver_bin, "#!/bin/sh\necho 'mosa 9.9.9'\n")
      File.chmod!(bad_ver_bin, 0o755)

      assert {:error, {:unsupported_version, "mosa 9.9.9"}} =
               ProcessHelper.verify_mosa_version(bad_ver_bin, deadline)

      early_exit_bin = Path.join(tmp_dir, "early_exit_mosa")
      File.write!(early_exit_bin, "#!/bin/sh\nexit 3\n")
      File.chmod!(early_exit_bin, 0o755)

      assert {:error, {:startup_exited, 3}} =
               ProcessHelper.open_mosa_port(
                 %{mosa_bin: early_exit_bin, lang: "C", heap_max_mib: 64, work_dir: tmp_dir},
                 deadline
               )
    end

    test "safe_call/4 が想定停止では無ログでフォールバックし、想定外終了では警告ログを記録する" do
      {stopped_pid, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^stopped_pid, :normal}

      silent_log =
        capture_log(fn ->
          assert {:error, :not_running} ==
                   ProcessHelper.safe_call(stopped_pid, :ping, {:error, :not_running}, "TestMod")
        end)

      assert silent_log == ""

      crashing_pid =
        spawn(fn ->
          receive do
            {:"$gen_call", _from, _req} -> exit(:boom_bug)
          end
        end)

      warn_log =
        capture_log(fn ->
          assert :fallback ==
                   ProcessHelper.safe_call(crashing_pid, {:op, 1}, :fallback, "TestMod")
        end)

      assert warn_log =~ "TestMod call :op exited unexpectedly: :boom_bug"
    end
  end

  defp receive_pid_line(port, acc \\ "") do
    receive do
      {^port, {:data, chunk}} ->
        buffer = acc <> chunk

        case String.split(buffer, "\n", parts: 2) do
          [line, _rest] ->
            line |> String.trim() |> String.to_integer()

          [_incomplete] ->
            receive_pid_line(port, buffer)
        end
    after
      2_000 ->
        flunk("子プロセスの PID 出力を受信できませんでした (buffer=#{inspect(acc)})")
    end
  end

  defp receive_tree_pids(port, acc \\ "", found \\ %{})

  defp receive_tree_pids(_port, _acc, %{child: _, grandchild: _} = found), do: found

  defp receive_tree_pids(port, acc, found) do
    receive do
      {^port, {:data, chunk}} ->
        buffer = acc <> chunk
        {lines, rest} = split_complete_lines(buffer)

        next_found =
          Enum.reduce(lines, found, fn line, map ->
            case String.split(String.trim(line), ":", parts: 2) do
              ["CHILD", pid_str] -> Map.put(map, :child, String.to_integer(pid_str))
              ["GRANDCHILD", pid_str] -> Map.put(map, :grandchild, String.to_integer(pid_str))
              _other -> map
            end
          end)

        receive_tree_pids(port, rest, next_found)
    after
      2_000 ->
        flunk("子・孫プロセスの PID 出力を受信できませんでした (found=#{inspect(found)}, buffer=#{inspect(acc)})")
    end
  end

  defp split_complete_lines(buffer) do
    parts = String.split(buffer, "\n")
    {Enum.slice(parts, 0..-2//1), List.last(parts)}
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

  defp wait_until(fun, retries \\ 100)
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
