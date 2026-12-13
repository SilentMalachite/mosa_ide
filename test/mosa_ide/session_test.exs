defmodule MosaIde.SessionTest do
  # 各テストが独立した Session プロセスを起動するため非同期実行できる
  use ExUnit.Case, async: true

  @moduletag :requires_mosa

  import Bitwise
  import ExUnit.CaptureLog

  alias MosaIde.{MosaBin, Session}

  setup_all do
    case MosaBin.resolve() do
      {:ok, mosa_bin} ->
        {:ok, mosa_bin: mosa_bin}

      {:error, reason} ->
        flunk("""
        mosa バイナリを解決できませんでした（理由: #{inspect(reason)}）。
        環境変数 MOSA_BIN_PATH に mosa 実行ファイルまたは配置ディレクトリのパスを設定してください。
        """)
    end
  end

  describe "基本クエリと UTF-8・正規化処理" do
    test "基本クエリ（束縛・true・false・ピリオド補完・空クエリ）を処理できる" do
      session = start_supervised!(Session)

      assert {:ok, "X = hello."} = Session.query(session, "X = hello.")
      assert {:ok, "true."} = Session.query(session, "true.")
      assert {:ok, "false."} = Session.query(session, "fail.")
      assert {:ok, "X = world."} = Session.query(session, "X = world")
      assert {:error, :empty_query} = Session.query(session, "")
      assert {:error, :empty_query} = Session.query(session, "   \n  ")
    end

    test "日本語アトム（UTF-8）を含むクエリを正しく送受信できる" do
      session = start_supervised!(Session)

      assert {:ok, "X = こんにちは."} = Session.query(session, "X = こんにちは.")
      assert {:ok, "N = 4."} = Session.query(session, "atom_length(ぷろろぐ, N).")
    end

    test "複数解・複数行クエリ・標準出力・プロンプト文字列リテラルを正しく切り出せる" do
      session = start_supervised!(Session)

      assert {:ok, "X = 1."} = Session.query(session, "X = 1 ; X = 2.")
      assert {:ok, "X = 1, Y = 2."} = Session.query(session, "X = 1,\nY = 2.")
      assert {:ok, "abc\ntrue."} = Session.query(session, "write(abc), nl.")
      assert {:ok, "X = '?- '."} = Session.query(session, "X = '?- '.")
    end

    test "debug/0 の前後でセッション状態を保ち、複数解と出力中のプロンプトを区別する" do
      session = start_supervised!(Session)
      os_pid = Session.os_pid(session)

      assert {:ok, "true."} = Session.query(session, "assertz(saved(ok)).")
      assert {:ok, "true."} = Session.query(session, "debug.")
      assert {:ok, "X = 1."} = Session.query(session, "X = 1 ; X = 2.")
      assert {:ok, "[debug] ?- \ntrue."} = Session.query(session, "write('[debug] ?- '), nl.")
      assert {:ok, "true."} = Session.query(session, "nodebug.")
      assert {:ok, "X = ok."} = Session.query(session, "saved(X).")
      assert Session.os_pid(session) == os_pid
    end

    test "trace/0 と notrace/0 の切替時に内部の完了確認コマンドがトレースで停止しない" do
      session = start_supervised!(Session)

      # system: の演算子を無効にしても内部コマンドは引き続き実行できる。
      assert {:ok, "true."} = Session.query(session, "op(0, xfy, ':').")
      assert {:ok, "true."} = Session.query(session, "trace.")
      assert {:ok, "true."} = Session.query(session, "notrace.")
      assert {:ok, "true."} = Session.query(session, "nodebug.")
      assert {:ok, "X = ok."} = Session.query(session, "X = ok.")
    end

    test "構文エラーや未定義述語のメッセージを取得した後もセッションを継続できる" do
      session = start_supervised!(Session)

      assert {:ok, syntax_out} = Session.query(session, "X = .")
      assert syntax_out =~ "構文エラー"

      assert {:ok, undef_out} = Session.query(session, "undefined_pred(1).")
      assert undef_out =~ "existence_error"

      assert {:ok, "X = still_alive."} = Session.query(session, "X = still_alive.")
    end

    test "コメント・0' 記法・未閉じクォート・改行・graphic 記号末尾・複数ゴールを処理できる" do
      session = start_supervised!(Session)

      assert {:ok, "X = hello."} = Session.query(session, "X = hello % 行末コメント")
      assert {:ok, "X = hello."} = Session.query(session, "X = hello. % 同一行コメント")

      query_with_comments = "% 先頭コメント\nX = hello.\n% 末尾コメント"
      assert {:ok, "X = hello."} = Session.query(session, query_with_comments)

      block_query = "/* ブロックコメント */ X = hello /* 末尾 */"
      assert {:ok, "X = hello."} = Session.query(session, block_query)

      assert {:ok, out} = Session.query(session, "X = '% keep %', Code is 0'%.")
      assert out =~ "% keep %"
      assert out =~ "Code = 37."

      assert {:ok, "X = 39."} = Session.query(session, "X is 0'''")
      assert {:ok, "X = 46."} = Session.query(session, "X is 0'.")
      assert {:ok, "X = ab."} = Session.query(session, "X = 'a\\\nb'")
      assert {:ok, "X = (+)."} = Session.query(session, "X = +")
      assert {:ok, "X = +. ."} = Session.query(session, "X = +.")

      assert {:error, :empty_query} = Session.query(session, "% コメントのみ\n  % 2行目")
      assert {:error, :empty_query} = Session.query(session, "/* ブロックコメントのみ */")
      assert {:error, :unterminated_quote} = Session.query(session, "X = 'abc")
      assert {:error, :unterminated_comment} = Session.query(session, "X = 1 /* 未閉じ")
      assert {:error, :newline_in_quote} = Session.query(session, "X = 'a\nb'.")
      assert {:error, :multiple_goals} = Session.query(session, "X = 1. Y = 2.")
      assert {:error, :invalid_utf8} = Session.query(session, <<"X = ", 0xFF, ".">>)
      assert {:error, :invalid_query} = Session.query(session, "X = 'a\0b'.")
      assert {:error, :unterminated_quote} = Session.query(session, "X = 0'\\\nY = injected.")

      # 1 行目に構文エラーを含む複数行クエリでも単一行化され、2 行目が独立ゴールとして実行されないこと
      assert {:ok, err_out} = Session.query(session, "X = (1 + ),\nassertz(injected_fact(1)).")
      assert err_out =~ "構文エラー"
      refute err_out =~ "?- "

      assert {:ok, check_out} = Session.query(session, "injected_fact(X).")
      assert check_out =~ "existence_error"
    end

    test "サブプロセスが非 UTF-8 バイト列を出力しても U+FFFD へサニタイズした有効な UTF-8 を返す" do
      tmp_dir = create_tmp_dir!()
      bad_utf8_mosa = Path.join(tmp_dir, "bad_utf8_mosa")

      File.write!(bad_utf8_mosa, """
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        echo "mosa 0.5.2"
        exit 0
      fi
      printf '?- '
      IFS= read -r q_line
      IFS= read -r _blank
      IFS= read -r marker_line
      marker=$(printf '%s' "$marker_line" | sed -n "s/.*'\\(__MOSA_IDE_SENTINEL_[0-9]*__\\)'.*/\\1/p")
      printf '%s\\n' "$q_line"
      printf 'bad\\377\\376end.\\n?- \\n%s\\n%s\\ntrue.\\n?- ' "$marker_line" "$marker"
      exec sleep 30
      """)

      File.chmod!(bad_utf8_mosa, 0o755)

      session =
        start_supervised!({Session, mosa_bin: bad_utf8_mosa}, id: :bad_utf8_output_session)

      assert {:ok, output} = Session.query(session, "X = 1.")
      assert String.valid?(output)
      assert output == "bad\uFFFDend."
    end
  end

  describe "タイムアウト・異常終了・リセット・競合からの復旧" do
    test "無限ループでタイムアウトした際に旧プロセスを強制終了し自動再起動する" do
      session = start_supervised!(Session)
      pid_before = Session.os_pid(session)
      assert is_integer(pid_before)

      assert {:error, :timeout} = Session.query(session, "repeat, fail.", timeout: 300)

      pid_after = Session.os_pid(session)
      assert is_integer(pid_after)
      assert pid_after != pid_before

      assert wait_until(fn -> not os_process_alive?(pid_before) end)
      assert {:ok, "X = recovered."} = Session.query(session, "X = recovered.")
    end

    test "halt(1) による異常終了後に自動復旧して次のクエリを実行できる" do
      session = start_supervised!(Session)
      pid_before = Session.os_pid(session)

      assert {:error, {:process_exited, 1}} = Session.query(session, "halt(1).")

      pid_after = Session.os_pid(session)
      assert is_integer(pid_after)
      assert pid_after != pid_before
      assert {:ok, "X = after_halt."} = Session.query(session, "X = after_halt.")
    end

    test "外部からの強制終了（SIGKILL）後に自動復旧して次のクエリを実行できる" do
      session = start_supervised!(Session)
      pid_before = Session.os_pid(session)
      assert is_integer(pid_before)

      kill_bin = System.find_executable("kill")
      assert is_binary(kill_bin)
      {_, 0} = System.cmd(kill_bin, ["-9", Integer.to_string(pid_before)], stderr_to_stdout: true)

      assert wait_until(fn ->
               pid_now = Session.os_pid(session)
               is_integer(pid_now) and pid_now != pid_before
             end)

      assert {:ok, "X = after_kill."} = Session.query(session, "X = after_kill.")
    end

    test "閉じたポートへの送信競合時にクラッシュせず {:error, :not_running} を返し自動再起動する" do
      session = start_supervised!(Session)
      old_os_pid = Session.os_pid(session)
      assert is_integer(old_os_pid)

      # Port.command/2 失敗の競合状態を再現するため、MosaIde.Session 構造体の内部フィールド :port を
      # 直接書き換えている（Session の状態構造を変更した場合は本テストもあわせて見直すこと）
      cat_bin = System.find_executable("cat")
      assert is_binary(cat_bin)
      closed_port = Port.open({:spawn_executable, cat_bin}, [:binary])
      Port.close(closed_port)

      :sys.replace_state(session, fn state -> %{state | port: closed_port} end)

      if kill_bin = System.find_executable("kill") do
        System.cmd(kill_bin, ["-9", Integer.to_string(old_os_pid)], stderr_to_stdout: true)
      end

      assert {:error, :not_running} = Session.query(session, "X = 1.")
      assert Process.alive?(session)

      new_os_pid = Session.os_pid(session)
      assert is_integer(new_os_pid)
      assert new_os_pid != old_os_pid

      assert {:ok, "X = recovered_from_race."} =
               Session.query(session, "X = recovered_from_race.")
    end

    test "reset/1 で状態を初期化でき、実行中クエリも安全に中断できる" do
      session = start_supervised!(Session)
      pid_before = Session.os_pid(session)

      assert {:ok, "true."} = Session.query(session, "assertz(temp_fact(42)).")
      assert {:ok, "X = 42."} = Session.query(session, "temp_fact(X).")

      assert :ok = Session.reset(session)
      pid_after = Session.os_pid(session)
      assert pid_after != pid_before

      assert {:ok, missing_out} = Session.query(session, "temp_fact(X).")
      assert missing_out =~ "existence_error"

      # 実行中クエリを別タスクから走らせ、busy?/1 で実行中を確認したうえで reset/1 で中断する
      task = Task.async(fn -> Session.query(session, "repeat, fail.", timeout: 10_000) end)

      assert wait_until(fn -> Session.busy?(session) end)
      assert :ok = Session.reset(session)
      assert {:error, :reset} = Task.await(task, 5_000)
      refute Session.busy?(session)

      assert {:ok, "X = after_reset."} = Session.query(session, "X = after_reset.")
    end

    test "クエリ実行中に別プロセスから query/2 を呼ぶと {:error, :busy} を返す" do
      session = start_supervised!(Session)
      refute Session.busy?(session)

      task = Task.async(fn -> Session.query(session, "repeat, fail.", timeout: 10_000) end)

      assert wait_until(fn -> Session.busy?(session) end)
      assert {:error, :busy} = Session.query(session, "X = 1.")

      assert :ok = Session.reset(session)
      assert {:error, :reset} = Task.await(task, 5_000)
      assert {:ok, "X = after_busy."} = Session.query(session, "X = after_busy.")
    end

    test "不正なタイムアウト指定で {:error, :invalid_timeout} を返し、30秒超の既定値でも動作する" do
      session = start_supervised!(Session)

      assert {:error, :invalid_timeout} = Session.query(session, "X = 1.", timeout: 0)
      assert {:error, :invalid_timeout} = Session.query(session, "X = 1.", timeout: -5)

      long_session = start_supervised!({Session, timeout: 60_000}, id: :long_timeout_session)
      assert {:ok, "X = long_ok."} = Session.query(long_session, "X = long_ok.")
    end

    test "未完了の暴走出力が上限を超過した場合は強制停止・自動再起動し {:error, :output_overflow} を返す" do
      session = start_supervised!({Session, max_output_bytes: 1_024}, id: :limited_session)
      pid_before = Session.os_pid(session)
      assert is_integer(pid_before)

      query = "repeat, write('0123456789abcdef'), fail."
      assert {:error, :output_overflow} = Session.query(session, query)

      pid_after = Session.os_pid(session)
      assert is_integer(pid_after)
      assert pid_after != pid_before

      assert wait_until(fn -> not os_process_alive?(pid_before) end)
      assert {:ok, "X = after_overflow."} = Session.query(session, "X = after_overflow.")
    end

    test "正常完了したクエリが出力上限を超過した場合は再起動せずセッション状態を保持する" do
      session =
        start_supervised!({Session, max_output_bytes: 200}, id: :complete_overflow_session)

      assert {:ok, "true."} = Session.query(session, "assertz(keep_fact(preserved)).")
      pid_before = Session.os_pid(session)

      query = "write('#{String.duplicate("a", 210)}')."
      assert {:error, :output_overflow} = Session.query(session, query)

      assert Session.os_pid(session) == pid_before
      assert {:ok, "X = preserved."} = Session.query(session, "keep_fact(X).")
    end

    test ":heap_max_mib でヒープ上限を制限できる" do
      session = start_supervised!({Session, heap_max_mib: 1}, id: :heap_limited_session)

      assert {:ok, output} = Session.query(session, "length(L, 1000000).")
      assert output =~ "ヒープが上限"
      assert {:ok, "X = after_heap."} = Session.query(session, "X = after_heap.")
    end
  end

  describe "起動検証・作業ディレクトリ・ライフサイクル・停止済み安全性" do
    test "child_spec の既定 restart が :temporary である" do
      assert %{restart: :temporary} = Session.child_spec([])
    end

    test "停止済みセッションに対する全公開 API 呼び出しで警告を出さず安全な値を返す" do
      {:ok, session} = Session.start_link(startup_timeout: 15_000)
      assert :ok = Session.reset(session)
      refute Session.busy?(session)
      assert is_integer(Session.os_pid(session))
      assert is_binary(Session.work_dir(session))

      ref = Process.monitor(session)
      assert :ok = Session.stop(session)
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}

      log =
        capture_log(fn ->
          assert {:error, :not_running} = Session.query(session, "X = 1.")
          assert {:error, :not_running} = Session.reset(session)
          refute Session.busy?(session)
          assert nil == Session.os_pid(session)
          assert nil == Session.work_dir(session)
          assert :ok = Session.stop(session)
        end)

      assert log == ""
    end

    test "想定外のクラッシュ理由による exit は安全にフォールバックしつつ警告ログを記録する" do
      crashing_pid =
        spawn(fn ->
          receive do
            {:"$gen_call", _from, _req} -> exit(:unexpected_internal_bug)
          end
        end)

      log =
        capture_log(fn ->
          assert {:error, :not_running} = Session.query(crashing_pid, "X = 1.")
        end)

      assert log =~ "unexpected_internal_bug"
    end

    test "セッション専用の一時作業ディレクトリ（乱数トークン・0o700）で実行され、終了時に削除される" do
      {:ok, session} = Session.start_link()
      work_dir = Session.work_dir(session)

      assert File.dir?(work_dir)
      assert work_dir != File.cwd!()
      assert Path.basename(work_dir) =~ ~r/^mosa_ide_session_[A-Za-z0-9_-]{16}$/
      assert {:ok, %File.Stat{mode: mode}} = File.stat(work_dir)
      assert band(mode, 0o777) == 0o700

      # 相対パスでファイルを作成してもプロジェクト直下ではなく一時作業ディレクトリに作られること
      filename = "mosa_cd_check_#{System.unique_integer([:positive])}.txt"

      assert {:ok, _out} =
               Session.query(
                 session,
                 "open('#{filename}', write, S), write(S, ok), close(S)."
               )

      assert File.read!(Path.join(work_dir, filename)) == "ok"
      refute File.exists?(Path.join(File.cwd!(), filename))

      ref = Process.monitor(session)
      assert :ok = Session.stop(session)
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}
      refute File.exists?(work_dir)
    end

    test ":mosa_bin にディレクトリパスを指定して起動・クエリ実行できる", %{mosa_bin: mosa_bin} do
      session =
        start_supervised!({Session, mosa_bin: Path.dirname(mosa_bin)}, id: :dir_bin_session)

      assert {:ok, "X = from_dir."} = Session.query(session, "X = from_dir.")
    end

    test ":mosa_bin に未存在パスや非実行可能ファイルを指定すると制御されたエラーを返す" do
      tmp_dir = create_tmp_dir!()

      # GenServer.start_link の {:stop, reason} によるリンク終了シグナルを捕捉する
      Process.flag(:trap_exit, true)

      missing = Path.join(tmp_dir, "missing_mosa")
      assert {:error, {:not_found, ^missing}} = Session.start_link(mosa_bin: missing)

      non_exec = Path.join(tmp_dir, "non_exec_mosa")
      File.write!(non_exec, "#!/bin/sh\nexit 0\n")
      File.chmod!(non_exec, 0o644)
      assert {:error, {:not_executable, ^non_exec}} = Session.start_link(mosa_bin: non_exec)
    end

    test "想定外バージョンのバイナリを指定すると {:unsupported_version, _} で停止する" do
      tmp_dir = create_tmp_dir!()
      fake_mosa = Path.join(tmp_dir, "fake_mosa")
      File.write!(fake_mosa, "#!/bin/sh\necho 'mosa 9.9.9'\n")
      File.chmod!(fake_mosa, 0o755)

      Process.flag(:trap_exit, true)

      capture_log(fn ->
        {:ok, pid} = Session.start_link(mosa_bin: fake_mosa)
        ref = Process.monitor(pid)

        assert_receive {:DOWN, ^ref, :process, ^pid, {:unsupported_version, "mosa 9.9.9"}}, 2_000
      end)
    end

    test "--version がハングしたときは :startup_timeout でプロセスを強制停止する" do
      tmp_dir = create_tmp_dir!()
      hanging_bin = Path.join(tmp_dir, "hanging_mosa")
      File.write!(hanging_bin, "#!/bin/sh\nexec sleep 30\n")
      File.chmod!(hanging_bin, 0o755)

      Process.flag(:trap_exit, true)

      capture_log(fn ->
        {:ok, pid} = Session.start_link(mosa_bin: hanging_bin, startup_timeout: 200)
        ref = Process.monitor(pid)

        assert_receive {:DOWN, ^ref, :process, ^pid, :version_check_timeout}, 2_000
      end)
    end

    test "初期プロンプトを出さずに大量出力するバイナリは :startup_output_overflow で強制停止する" do
      tmp_dir = create_tmp_dir!()
      noisy_bin = Path.join(tmp_dir, "noisy_mosa")

      File.write!(noisy_bin, """
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        echo "mosa 0.5.2"
        exit 0
      fi
      head -c 6000 /dev/zero | tr '\\0' 'a'
      exec sleep 30
      """)

      File.chmod!(noisy_bin, 0o755)

      Process.flag(:trap_exit, true)

      capture_log(fn ->
        {:ok, pid} = Session.start_link(mosa_bin: noisy_bin, startup_timeout: 5_000)
        ref = Process.monitor(pid)

        assert_receive {:DOWN, ^ref, :process, ^pid, :startup_output_overflow}, 2_000
      end)
    end

    test "再起動時に実行ファイルが消失していても ErlangError で落ちず {:error, {:spawn_failed, :enoent}} を返す",
         %{mosa_bin: mosa_bin} do
      tmp_dir = create_tmp_dir!()
      wrapper = Path.join(tmp_dir, "mosa_wrapper")
      File.write!(wrapper, "#!/bin/sh\nexec \"#{mosa_bin}\" \"$@\"\n")
      File.chmod!(wrapper, 0o755)

      Process.flag(:trap_exit, true)

      capture_log(fn ->
        {:ok, session} = Session.start_link(mosa_bin: wrapper)
        work_dir = Session.work_dir(session)
        assert {:ok, "X = ok."} = Session.query(session, "X = ok.")

        File.rm!(wrapper)
        ref = Process.monitor(session)

        assert {:error, {:spawn_failed, :enoent}} = Session.reset(session)

        assert_receive {:DOWN, ^ref, :process, ^session,
                        {:restart_failed, {:spawn_failed, :enoent}}},
                       2_000

        refute File.exists?(work_dir)
      end)
    end
  end

  describe "非リンク起動（start/1・:owner 監視）と consult/3" do
    test "start/1 で :owner を指定した場合、オーナー強制終了（:kill）時に自律停止して mosa と作業ディレクトリを片付ける" do
      assert {:error, :invalid_options} = Session.start(owner: :invalid_owner)

      owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn ->
        if Process.alive?(owner), do: Process.exit(owner, :kill)
      end)

      assert {:ok, session} = Session.start(owner: owner)

      on_exit(fn ->
        Session.stop(session)
      end)

      session_ref = Process.monitor(session)

      assert {:ok, "X = alive."} = Session.query(session, "X = alive.")
      os_pid = Session.os_pid(session)
      work_dir = Session.work_dir(session)
      assert is_integer(os_pid)
      assert File.dir?(work_dir)

      # オーナーを :kill で強制終了しても :owner 監視により Session と外部プロセスが確実に終了すること
      Process.exit(owner, :kill)

      assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}, 2_000
      assert wait_until(fn -> not os_process_alive?(os_pid) end)
      assert wait_until(fn -> not File.exists?(work_dir) end)
    end

    test "consult/3 でディレクティブ出力（改行あり・なし）・述語置換・空コードによる旧述語削除を正しく処理できる" do
      session = start_supervised!(Session)

      # 末尾改行なしの :- write/1 ディレクティブ出力も正しく切り出せること
      assert {:ok, "inline_ok"} = Session.consult(session, ":- write(inline_ok).\np(1).\n")
      assert {:ok, "X = 1."} = Session.query(session, "p(X).")

      # 末尾改行ありのディレクティブ出力と述語の上書きが反映されること
      assert {:ok, "line_ok"} = Session.consult(session, ":- write(line_ok), nl.\np(2).\n")
      assert {:ok, "X = 2."} = Session.query(session, "p(X).")

      # 空コードの再読み込みで main.pl 由来の旧述語が消去されること
      assert {:ok, ""} = Session.consult(session, "")
      assert {:ok, out} = Session.query(session, "p(X).")
      assert out =~ "existence_error"
    end

    test "空白なしの run:-lists:member でも同名のローカル述語と呼び分けられる" do
      session = start_supervised!(Session)

      code = """
      :- use_module(library(lists), []).
      member(_, _) :- fail.
      run:-lists:member(1, [1]).
      """

      assert {:ok, _} = Session.consult(session, code)
      assert {:ok, "false."} = Session.query(session, "member(1, [1]).")
      assert {:ok, "true."} = Session.query(session, "run.")
    end

    test "consult/3 の debug 指令でプロンプトが変わっても読み込んだ述語を実行できる" do
      session = start_supervised!(Session)

      assert {:ok, ""} = Session.consult(session, ":- debug.\nloaded(ok).\n")
      assert {:ok, "X = ok."} = Session.query(session, "loaded(X).")
    end

    test "consult/3 の入力検証・読み込み失敗・読み込み中タイムアウト復旧・reset 時の main.pl 削除が動作する" do
      session = start_supervised!(Session)
      work_dir = Session.work_dir(session)
      main_pl = Path.join(work_dir, "main.pl")

      assert {:error, :invalid_utf8} = Session.consult(session, <<0xFF, 0xFE>>)
      assert {:error, :invalid_source} = Session.consult(session, "a(1).\0")
      assert {:error, :invalid_timeout} = Session.consult(session, "a(1).\n", timeout: 0)

      assert {:error, {:consult_failed, syntax_msg}} = Session.consult(session, "broken(1\n")
      assert syntax_msg != ""

      assert {:error, {:consult_failed, fail_msg}} = Session.consult(session, ":- fail.\n")
      assert fail_msg != ""

      # 読み込み時の無限ループディレクティブでもタイムアウトにより強制終了・再起動できること
      pid_before = Session.os_pid(session)

      assert {:error, :timeout} =
               Session.consult(session, ":- repeat, fail.\n", timeout: 300)

      pid_after = Session.os_pid(session)
      assert is_integer(pid_after)
      assert pid_after != pid_before
      assert wait_until(fn -> not os_process_alive?(pid_before) end)

      assert {:ok, "X = after_consult_timeout."} =
               Session.query(session, "X = after_consult_timeout.")

      # reset/1 実行後は作業ディレクトリ内の main.pl が削除されていること
      assert {:ok, ""} = Session.consult(session, "keep(1).\n")
      assert File.exists?(main_pl)
      assert :ok = Session.reset(session)
      refute File.exists?(main_pl)
    end

    test "外部 :work_dir 指定時は consult/3 を拒否し、reset/1 でも既存の main.pl を上書き・削除しない" do
      tmp_dir = create_tmp_dir!()
      existing_main = Path.join(tmp_dir, "main.pl")
      original_content = "existing_user_fact(keep).\n"
      File.write!(existing_main, original_content)

      session = start_supervised!({Session, work_dir: tmp_dir})

      assert {:error, :external_work_dir} = Session.consult(session, "overwrite(bad).\n")
      assert File.read!(existing_main) == original_content

      assert :ok = Session.reset(session)
      assert File.read!(existing_main) == original_content
    end
  end

  defp create_tmp_dir! do
    token = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    tmp_dir = Path.join(System.tmp_dir!(), "mosa_session_test_#{token}")

    File.mkdir!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)
    tmp_dir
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
