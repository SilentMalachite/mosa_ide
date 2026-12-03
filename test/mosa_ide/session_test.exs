defmodule MosaIde.SessionTest do
  # 各テストが独立した Session プロセスを起動するため非同期実行できる
  use ExUnit.Case, async: true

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

  describe "基本クエリと UTF-8 処理" do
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

    test "構文エラーや未定義述語のメッセージを取得した後もセッションを継続できる" do
      session = start_supervised!(Session)

      assert {:ok, syntax_out} = Session.query(session, "X = .")
      assert syntax_out =~ "構文エラー"

      assert {:ok, undef_out} = Session.query(session, "undefined_pred(1).")
      assert undef_out =~ "existence_error"

      assert {:ok, "X = still_alive."} = Session.query(session, "X = still_alive.")
    end

    test "コメント付きクエリを正しく前処理して実行でき、クォート内は保持する" do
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

      assert {:error, :empty_query} = Session.query(session, "% コメントのみ\n  % 2行目")
      assert {:error, :empty_query} = Session.query(session, "/* ブロックコメントのみ */")
    end
  end

  describe "タイムアウト・異常終了・リセットからの復旧" do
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

      # 実行中クエリを別タスクから走らせ、reset/1 で中断できることを検証する
      task = Task.async(fn -> Session.query(session, "repeat, fail.", timeout: 10_000) end)

      assert wait_until(fn -> :sys.get_state(session).current != nil end)
      assert :ok = Session.reset(session)
      assert {:error, :reset} = Task.await(task, 5_000)

      assert {:ok, "X = after_reset."} = Session.query(session, "X = after_reset.")
    end

    test "クエリ実行中に別プロセスから query/2 を呼ぶと {:error, :busy} を返す" do
      session = start_supervised!(Session)
      task = Task.async(fn -> Session.query(session, "repeat, fail.", timeout: 10_000) end)

      assert wait_until(fn -> :sys.get_state(session).current != nil end)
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
      assert :sys.get_state(long_session).default_timeout == 60_000
      assert {:ok, "X = long_ok."} = Session.query(long_session, "X = long_ok.")
    end

    test "出力サイズ上限を超過した場合は強制停止・自動再起動し {:error, :output_overflow} を返す" do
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
  end

  describe ":mosa_bin オプションの解決と検証" do
    test ":mosa_bin にディレクトリパスを指定して起動・クエリ実行できる", %{mosa_bin: mosa_bin} do
      session =
        start_supervised!({Session, mosa_bin: Path.dirname(mosa_bin)}, id: :dir_bin_session)

      assert {:ok, "X = from_dir."} = Session.query(session, "X = from_dir.")
    end

    test ":mosa_bin に未存在パスや非実行可能ファイルを指定すると制御されたエラーを返す" do
      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "mosa_session_test_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      # GenServer.start_link の {:stop, reason} によるリンク終了シグナルを捕捉する
      Process.flag(:trap_exit, true)

      missing = Path.join(tmp_dir, "missing_mosa")
      assert {:error, {:not_found, ^missing}} = Session.start_link(mosa_bin: missing)

      non_exec = Path.join(tmp_dir, "non_exec_mosa")
      File.write!(non_exec, "#!/bin/sh\nexit 0\n")
      File.chmod!(non_exec, 0o644)
      assert {:error, {:not_executable, ^non_exec}} = Session.start_link(mosa_bin: non_exec)
    end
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
