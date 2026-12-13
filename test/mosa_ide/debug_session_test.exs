defmodule MosaIde.DebugSessionTest do
  use ExUnit.Case, async: true

  @moduletag :requires_mosa

  import Bitwise
  import ExUnit.CaptureLog

  alias MosaIde.{DebugSession, MosaBin}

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

  describe "基本トレース（Call / Exit / Redo / Fail / Exception・ロケール・混在出力）" do
    test "grandparent/2 のトレースで Call / Exit の深さ遷移と完了結果を取得できる" do
      code = """
      parent(alice, bob).
      parent(bob, charlie).
      grandparent(X, Z) :- parent(X, Y), parent(Y, Z).
      """

      session = start_supervised!(DebugSession)
      assert DebugSession.phase(session) == :idle

      # 1. Call (1) grandparent(alice, _G1)
      assert {:ok, s1} = DebugSession.start_trace(session, code, "grandparent(alice, Who).")
      assert s1.status == :paused
      assert DebugSession.phase(session) == :paused

      assert %{port: :call, depth: 1, goal: "grandparent(alice,_G1)", leashed?: true} =
               s1.current_entry

      assert s1.entries == [s1.current_entry]

      # 2. Call (2) parent(alice, _G1)
      assert {:ok, s2} = DebugSession.step(session, :creep)
      assert s2.status == :paused
      assert %{port: :call, depth: 2, goal: "parent(alice,_G1)"} = s2.current_entry

      # 3. Exit (2) parent(alice, bob)
      assert {:ok, s3} = DebugSession.step(session, :creep)
      assert s3.status == :paused
      assert %{port: :exit, depth: 2, goal: "parent(alice,bob)"} = s3.current_entry

      # 4. Call (2) parent(bob, _G1)
      assert {:ok, s4} = DebugSession.step(session, :creep)
      assert s4.status == :paused
      assert %{port: :call, depth: 2, goal: "parent(bob,_G1)"} = s4.current_entry

      # 5. Exit (2) parent(bob, charlie)
      assert {:ok, s5} = DebugSession.step(session, :creep)
      assert s5.status == :paused
      assert %{port: :exit, depth: 2, goal: "parent(bob,charlie)"} = s5.current_entry

      # 6. Exit (1) grandparent(alice, charlie)
      assert {:ok, s6} = DebugSession.step(session, :creep)
      assert s6.status == :paused
      assert %{port: :exit, depth: 1, goal: "grandparent(alice,charlie)"} = s6.current_entry

      # 7. 完了
      assert {:ok, s7} = DebugSession.step(session, :creep)
      assert s7.status == :completed
      assert s7.prompt == :trace
      assert s7.current_entry == nil
      assert s7.output == "Who = charlie."
      assert DebugSession.phase(session) == :completed
    end

    test "Unicode 大文字・タイトルケースで始まる変数の確定解と選択点を認識する" do
      session = start_supervised!(DebugSession)

      assert {:ok, %{status: :paused}} = DebugSession.start_trace(session, "p(1).", "p(Γ).")
      assert {:ok, %{status: :completed, output: "Γ = 1."}} = DebugSession.step(session, :nodebug)

      assert {:ok, %{status: :paused}} =
               DebugSession.start_trace(session, "p(1). p(2).", "p(ǅ値).")

      assert {:ok, %{status: :awaiting_choice, output: "ǅ値 = 1"}} =
               DebugSession.step(session, :nodebug)

      assert {:ok, %{status: :completed, output: "ǅ値 = 2."}} =
               DebugSession.step(session, :next_solution)
    end

    test "バックトラックで Fail と Redo のポートを順に観測できる" do
      code = """
      c(1).
      c(2).
      """

      session = start_supervised!(DebugSession)

      assert {:ok, s1} = DebugSession.start_trace(session, code, "c(X), X > 1.")
      assert %{port: :call, goal: "c(_G1)"} = s1.current_entry

      assert {:ok, s2} = DebugSession.step(session, :creep)
      assert %{port: :exit, goal: "c(1)"} = s2.current_entry

      assert {:ok, s3} = DebugSession.step(session, :creep)
      assert %{port: :call, goal: "1>1"} = s3.current_entry

      assert {:ok, s4} = DebugSession.step(session, :creep)
      assert %{port: :fail, goal: "1>1"} = s4.current_entry

      assert {:ok, s5} = DebugSession.step(session, :creep)
      assert %{port: :redo, goal: "c(_G1)"} = s5.current_entry

      assert {:ok, s6} = DebugSession.step(session, :creep)
      assert %{port: :exit, goal: "c(2)"} = s6.current_entry

      assert {:ok, s7} = DebugSession.step(session, :creep)
      assert %{port: :call, goal: "2>1"} = s7.current_entry

      assert {:ok, s8} = DebugSession.step(session, :creep)
      assert %{port: :exit, goal: "2>1"} = s8.current_entry

      assert {:ok, s9} = DebugSession.step(session, :creep)
      assert s9.status == :completed
      assert s9.output == "X = 2."
    end

    test "例外ポート（Exception）・日本語 UTF-8・英語ロケール・改行なし write/1 出力分離を処理できる" do
      code = """
      bad :- throw(oops).
      親(花子, 太郎).
      say :- write('hello world'), true.
      """

      session = start_supervised!(DebugSession)

      # Exception ポート
      assert {:ok, e1} = DebugSession.start_trace(session, code, "catch(bad, E, true).")
      assert %{port: :call, goal: "bad"} = e1.current_entry

      assert {:ok, e2} = DebugSession.step(session, :creep)
      assert %{port: :exception, goal: "bad oops"} = e2.current_entry

      assert {:ok, e3} = DebugSession.step(session, :creep)
      assert e3.status == :completed
      assert e3.output == "E = oops."

      # 日本語 UTF-8 述語（連続 start_trace での自動クリーン再起動も兼ねる）
      assert {:ok, j1} = DebugSession.start_trace(session, code, "親(花子, Who).")
      assert %{port: :call, goal: "親(花子,_G1)"} = j1.current_entry

      assert {:ok, j2} = DebugSession.step(session, :creep)
      assert %{port: :exit, goal: "親(花子,太郎)"} = j2.current_entry

      assert {:ok, j3} = DebugSession.step(session, :creep)
      assert j3.status == :completed
      assert j3.output == "Who = 太郎."

      # 改行なし write/1 とポート行が連結されても output_lines とポートを分離できる
      assert {:ok, w1} = DebugSession.start_trace(session, code, "say.")
      assert %{port: :call, goal: "say"} = w1.current_entry
      assert {:ok, w2} = DebugSession.step(session, :creep)
      assert %{port: :call, goal: "write('hello world')"} = w2.current_entry
      assert {:ok, w3} = DebugSession.step(session, :creep)
      assert %{port: :exit, goal: "write('hello world')"} = w3.current_entry
      assert w3.output_lines == ["hello world"]
      assert w3.output == "hello world"

      # 英語ロケール (LANG=C)
      en_session = start_supervised!({DebugSession, lang: "C"}, id: :en_debug_session)
      assert {:ok, en1} = DebugSession.start_trace(en_session, code, "catch(bad, E, true).")
      assert %{port: :call, goal: "bad"} = en1.current_entry
      assert {:ok, en2} = DebugSession.step(en_session, :creep)
      assert %{port: :exception, goal: "bad oops"} = en2.current_entry
    end
  end

  describe "各デバッガコマンド（:skip / :retry / :fail / :goals / :write / :nodebug / :abort / :leap）" do
    test ":skip / :retry / :fail / :goals / :write を正しく処理し :goals/:write で履歴重複しない" do
      code = """
      len([], 0).
      len([_|T], N) :- len(T, M), N is M + 1.
      """

      session = start_supervised!(DebugSession)

      # :goals と :skip の検証
      assert {:ok, s1} = DebugSession.start_trace(session, code, "len([a], N).")
      assert %{port: :call, depth: 1, goal: "len([a],_G1)"} = s1.current_entry

      assert {:ok, s2} = DebugSession.step(session, :creep)
      assert %{port: :call, depth: 2, goal: "len([],_G1)"} = s2.current_entry

      assert {:ok, g_res} = DebugSession.step(session, :goals)
      assert g_res.status == :paused
      assert g_res.entries == []
      assert g_res.current_entry.goal == "len([],_G1)"

      assert g_res.goal_stack == [
               %{depth: 2, goal: "len([],_G1)"},
               %{depth: 1, goal: "len([a],_G1)"}
             ]

      assert {:ok, w_res} = DebugSession.step(session, :write)
      assert w_res.status == :paused
      assert w_res.entries == []
      assert w_res.current_entry.goal == "len([],_G1)"
      assert w_res.output =~ "len([],_G1)"

      # Call (2) で :skip -> Exit (2) にスキップ
      assert {:ok, skipped} = DebugSession.step(session, :skip)
      assert skipped.status == :paused
      assert %{port: :exit, depth: 2, goal: "len([],0)"} = skipped.current_entry

      # Exit (2) で :retry -> Call (2) に戻る
      assert {:ok, retried} = DebugSession.step(session, :retry)
      assert retried.status == :paused
      assert %{port: :call, depth: 2, goal: "len([],_G1)"} = retried.current_entry

      # Call (2) で :fail -> Fail (2) になる
      assert {:ok, failed} = DebugSession.step(session, :fail)
      assert failed.status == :paused
      assert %{port: :fail, depth: 2, goal: "len([],_G1)"} = failed.current_entry

      # そのまま進めると Fail (1) -> false.
      assert {:ok, fail_root} = DebugSession.step(session, :creep)
      assert %{port: :fail, depth: 1, goal: "len([a],_G1)"} = fail_root.current_entry

      assert {:ok, done} = DebugSession.step(session, :creep)
      assert done.status == :completed
      assert done.output == "false."
    end

    test ":nodebug・:abort・:leap（スパイポイント跳躍）が動作し :abort 後も新規トレースを開始できる" do
      code = """
      step_before(1).
      target(1).
      wrapper(X) :- step_before(X), target(X).
      """

      session = start_supervised!(DebugSession)

      # :leap でスパイポイント設定済みの target/1 まで跳躍する
      assert {:ok, l1} = DebugSession.start_trace(session, code, "spy(target/1), wrapper(1).")
      assert %{port: :call, depth: 1, goal: "wrapper(1)"} = l1.current_entry

      assert {:ok, l2} = DebugSession.step(session, :leap)
      assert l2.status == :paused
      assert %{port: :call, depth: 2, goal: "target(1)"} = l2.current_entry

      # :nodebug でデバッグを解除して最後まで実行完了
      assert {:ok, nd} = DebugSession.step(session, :nodebug)
      assert nd.status == :completed
      assert nd.prompt == :normal
      assert nd.output == "true."

      # :abort で途中中断し、その後新しい start_trace を開始できる
      assert {:ok, a1} = DebugSession.start_trace(session, code, "wrapper(1).")
      assert %{port: :call, goal: "wrapper(1)"} = a1.current_entry

      assert {:ok, aborted} = DebugSession.step(session, :abort)
      assert aborted.status == :aborted
      assert aborted.prompt == :trace
      assert aborted.current_entry == nil
      assert DebugSession.phase(session) == :aborted

      assert {:ok, restarted} = DebugSession.start_trace(session, code, "target(1).")
      assert restarted.status == :paused
      assert %{port: :call, goal: "target(1)"} = restarted.current_entry
    end
  end

  describe "複数解（選択点待機 :awaiting_choice と :next_solution / :accept_solution / :abort）" do
    test "選択点で停止し :next_solution で次解、:accept_solution で確定、:abort で中断できる" do
      code = """
      c(1).
      c(2).
      c(3).
      """

      session = start_supervised!(DebugSession)

      # 1. :next_solution で再試行へ進み、最後まで到達
      assert {:ok, s1} = DebugSession.start_trace(session, code, "c(X).")
      assert %{port: :call, goal: "c(_G1)"} = s1.current_entry

      assert {:ok, s2} = DebugSession.step(session, :creep)
      assert %{port: :exit, goal: "c(1)"} = s2.current_entry

      assert {:ok, ch1} = DebugSession.step(session, :creep)
      assert ch1.status == :awaiting_choice
      assert ch1.current_entry == nil
      assert ch1.output == "X = 1"
      assert DebugSession.phase(session) == :awaiting_choice

      assert {:ok, r1} = DebugSession.step(session, :next_solution)
      assert r1.status == :paused
      assert %{port: :redo, goal: "c(_G1)"} = r1.current_entry

      # :nodebug で残りの解へ進み、再び選択点で停止させる
      assert {:ok, ch2} = DebugSession.step(session, :nodebug)
      assert ch2.status == :awaiting_choice
      assert ch2.output == "X = 2"

      assert {:ok, done} = DebugSession.step(session, :next_solution)
      assert done.status == :completed
      assert done.prompt == :normal
      assert done.output == "X = 3."

      # 2. :accept_solution で複数解の途中で確定終了する
      assert {:ok, _} = DebugSession.start_trace(session, code, "c(X).")
      assert {:ok, _} = DebugSession.step(session, :creep)
      assert {:ok, ch_acc} = DebugSession.step(session, :creep)
      assert ch_acc.status == :awaiting_choice

      assert {:ok, accepted} = DebugSession.step(session, :accept_solution)
      assert accepted.status == :completed
      assert accepted.prompt == :trace
      assert DebugSession.phase(session) == :completed

      # 3. :awaiting_choice から :abort でクリーン再起動中断する
      assert {:ok, _} = DebugSession.start_trace(session, code, "c(X).")
      assert {:ok, _} = DebugSession.step(session, :creep)
      assert {:ok, ch_abort} = DebugSession.step(session, :creep)
      assert ch_abort.status == :awaiting_choice
      pid_before_abort = DebugSession.os_pid(session)

      assert {:ok, aborted} = DebugSession.step(session, :abort)
      assert aborted.status == :aborted
      assert DebugSession.phase(session) == :aborted
      pid_after_abort = DebugSession.os_pid(session)
      assert is_integer(pid_after_abort)
      assert pid_after_abort != pid_before_abort

      assert {:ok, next_run} = DebugSession.start_trace(session, code, "c(1).")
      assert next_run.status == :paused
    end

    test "ポート表記を含むアトムに束縛されても選択点で停止し次の解を取得できる" do
      session = start_supervised!(DebugSession)
      code = "c(' Call: (1) foo'). c(other)."

      assert {:ok, %{status: :paused}} = DebugSession.start_trace(session, code, "c(X).")

      assert {:ok, %{status: :awaiting_choice, entries: [], output: "X = ' Call: (1) foo'"}} =
               DebugSession.step(session, :nodebug, timeout: 1_000)

      assert {:ok, %{status: :completed, output: "X = other."}} =
               DebugSession.step(session, :next_solution)
    end

    test "改行なし write/1 前置・graphic 記号末尾（.. / +.）・非 ASCII 変数名の選択点待機を正しく処理できる" do
      code = """
      a.
      a.
      p(1).
      p(2).
      g(..).
      g(+.).
      g(ok).
      """

      session = start_supervised!(DebugSession)

      # 1. 改行なし write(hi) 前置 + 変数なし（"hitrue"）
      assert {:ok, _} = DebugSession.start_trace(session, code, "a, write(hi).")
      assert {:ok, ch_true} = DebugSession.step(session, :nodebug)
      assert ch_true.status == :awaiting_choice
      assert ch_true.output == "hitrue"
      assert {:ok, done_true} = DebugSession.step(session, :next_solution)
      assert done_true.status == :completed
      assert done_true.output == "hitrue."

      # 2. 改行なし write(hi) 前置 + 自由変数（"hiX = 1"）
      assert {:ok, _} = DebugSession.start_trace(session, code, "p(X), write(hi).")
      assert {:ok, ch_var} = DebugSession.step(session, :nodebug)
      assert ch_var.status == :awaiting_choice
      assert ch_var.output == "hiX = 1"
      assert {:ok, done_var} = DebugSession.step(session, :accept_solution)
      assert done_var.status == :completed

      # 3. ピリオドで終わる graphic 記号アトム束縛（"X = ..", "X = +."）
      assert {:ok, _} = DebugSession.start_trace(session, code, "g(X).")
      assert {:ok, ch_dot1} = DebugSession.step(session, :nodebug)
      assert ch_dot1.status == :awaiting_choice
      assert ch_dot1.output == "X = .."

      assert {:ok, ch_dot2} = DebugSession.step(session, :next_solution)
      assert ch_dot2.status == :awaiting_choice
      assert ch_dot2.output == "X = +."

      assert {:ok, done_dot} = DebugSession.step(session, :next_solution)
      assert done_dot.status == :completed
      assert done_dot.output == "X = ok."

      # 4. 非 ASCII 文字を含む変数名（"X_日本語 = 1", "_太郎 = 1"）
      assert {:ok, _} = DebugSession.start_trace(session, code, "p(X_日本語).")
      assert {:ok, ch_ja1} = DebugSession.step(session, :nodebug)
      assert ch_ja1.status == :awaiting_choice
      assert ch_ja1.output == "X_日本語 = 1"
      assert {:ok, done_ja1} = DebugSession.step(session, :next_solution)
      assert done_ja1.status == :completed
      assert done_ja1.output == "X_日本語 = 2."

      assert {:ok, _} = DebugSession.start_trace(session, code, "p(_太郎).")
      assert {:ok, ch_ja2} = DebugSession.step(session, :nodebug)
      assert ch_ja2.status == :awaiting_choice
      assert ch_ja2.output == "_太郎 = 1"
      assert {:ok, done_ja2} = DebugSession.step(session, :accept_solution)
      assert done_ja2.status == :completed
    end

    test ":awaiting_choice 中に想定外の遅延出力を受信した場合は自動再起動して :idle へ再同期する" do
      code = """
      c(1).
      c(2).
      """

      session = start_supervised!(DebugSession)

      assert {:ok, _} = DebugSession.start_trace(session, code, "c(X).")
      assert {:ok, ch} = DebugSession.step(session, :nodebug)
      assert ch.status == :awaiting_choice

      state_before = :sys.get_state(session)
      pid_before = state_before.os_pid
      port = state_before.port

      log =
        capture_log(fn ->
          # 偽陽性後に実プロセスから遅れて追加出力が届いたシナリオを再現する
          send(session, {port, {:data, " 呼出: (1) late_goal ? "}})
          assert wait_until(fn -> DebugSession.phase(session) == :idle end)
        end)

      assert log =~ "選択点待機中に想定外の出力を受信したため"
      assert DebugSession.os_pid(session) != pid_before
      assert {:error, {:invalid_state, :idle}} = DebugSession.step(session, :next_solution)

      # 再同期後も新しいトレースを正常開始できること
      assert {:ok, res} = DebugSession.start_trace(session, code, "c(1).")
      assert res.status == :paused
    end

    test "UTF-8 エコーと完了プロンプトがチャンク境界で分割されても正しく処理できる" do
      tmp_dir = create_tmp_dir!()
      split_mosa = Path.join(tmp_dir, "split_utf8_mosa")
      output = String.duplicate("a", 27) <> "true."

      # "trace, (親).\n"（14バイト）のうち "親"（\350\246\252）の途中までを先行出力し、
      # UTF-8 サニタイズによるバイト膨張が起きてもエコー除去が壊れないことを検証する
      File.write!(split_mosa, """
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        echo "mosa 0.5.2"
        exit 0
      fi
      printf '?- '
      read -r consult_line
      printf '%s\\ntrue.\\n?- ' "$consult_line"
      read -r _trace_line
      printf 'trace, (\\350\\246'
      sleep 0.05
      printf '\\252).\\n \\345\\221\\274\\345\\207\\272: (1) \\350\\246\\252 ? '
      read -r _cmd
      printf 'c\\n#{output}\\n[trace] ?-'
      sleep 0.05
      printf ' '
      exec sleep 30
      """)

      File.chmod!(split_mosa, 0o755)

      session =
        start_supervised!(
          {DebugSession,
           mosa_bin: split_mosa, choice_settle_ms: 10, max_output_bytes: byte_size(output)}
        )

      assert {:ok, paused} = DebugSession.start_trace(session, "親.\n", "親.")
      assert paused.status == :paused
      assert paused.output_lines == []
      assert %{port: :call, depth: 1, goal: "親", leashed?: true} = paused.current_entry

      assert {:ok, done} = DebugSession.step(session, :creep)
      assert done.status == :completed
      assert done.output == output
    end
  end

  describe "即時完了・クリーン状態分離・consult 失敗・入力／状態バリデーション" do
    test "ポートを持たないゴール（true. / fail.）は即座に :completed を返し、連続 start_trace で状態が漏れない" do
      session = start_supervised!(DebugSession)

      assert {:ok, t_res} = DebugSession.start_trace(session, "p(1).\n", "true.")
      assert t_res.status == :completed
      assert t_res.output == "true."
      assert DebugSession.phase(session) == :completed

      assert {:ok, f_res} = DebugSession.start_trace(session, "p(1).\n", "fail.")
      assert f_res.status == :completed
      assert f_res.output == "false."

      # 前回 assertz したファクトが次回 start_trace に残らないこと
      assert {:ok, a_res} =
               DebugSession.start_trace(session, "p(1).\n", "assertz(ephemeral_fact(99)), p(1).")

      assert a_res.status == :paused
      assert {:ok, _} = DebugSession.step(session, :nodebug)

      assert {:ok, check_res} = DebugSession.start_trace(session, "q(2).\n", "ephemeral_fact(X).")
      assert check_res.status == :paused
      assert {:ok, done_res} = DebugSession.step(session, :nodebug)
      assert done_res.status == :completed
      assert done_res.output =~ "existence_error"
    end

    test "consult 時の構文エラー・失敗・:- trace 停止ディレクティブから復帰できる" do
      session = start_supervised!(DebugSession)

      assert {:error, {:consult_failed, syntax_msg}} =
               DebugSession.start_trace(session, "broken(1\n", "true.")

      assert syntax_msg != ""
      assert DebugSession.phase(session) == :idle

      assert {:error, {:consult_failed, fail_msg}} =
               DebugSession.start_trace(session, ":- fail.\n", "true.")

      assert fail_msg != ""

      pid_before = DebugSession.os_pid(session)

      assert {:error, {:consult_failed, trace_msg}} =
               DebugSession.start_trace(session, ":- trace, p(1).\np(1).\n", "p(1).")

      assert trace_msg =~ "trace/0"
      assert DebugSession.phase(session) == :idle
      assert DebugSession.os_pid(session) != pid_before

      # consult の :- write/1 出力は start_trace の返り値に統合される
      assert {:ok, ok_res} =
               DebugSession.start_trace(session, ":- write(loaded_ok), nl.\np(1).\n", "p(X).")

      assert ok_res.status == :paused
      assert ok_res.output_lines == ["loaded_ok"]
    end

    test "不正な入力・コマンド・状態・タイムアウト指定を適切に拒否する" do
      session = start_supervised!(DebugSession)

      assert {:error, :invalid_timeout} =
               DebugSession.start_trace(session, "p(1).\n", "p(1).", timeout: 0)

      assert {:error, :invalid_utf8} = DebugSession.start_trace(session, <<0xFF, 0xFE>>, "true.")
      assert {:error, :invalid_source} = DebugSession.start_trace(session, "p(1).\0", "true.")
      assert {:error, :empty_query} = DebugSession.start_trace(session, "p(1).\n", "   ")

      assert {:error, :multiple_goals} =
               DebugSession.start_trace(session, "p(1).\n", "p(1). p(2).")

      assert {:error, :invalid_utf8} =
               DebugSession.start_trace(session, "p(1).\n", <<"p(", 0xFF, ").">>)

      assert {:error, :invalid_query} =
               DebugSession.start_trace(session, "p(1).\n", "p('a\0b').")

      assert {:error, :unterminated_quote} =
               DebugSession.start_trace(session, "p(1).\n", "X = 0'\\\nY = injected.")

      assert {:error, :invalid_command} = DebugSession.step(session, :unknown_cmd)
      assert {:error, :invalid_timeout} = DebugSession.step(session, :creep, timeout: -1)
      assert {:error, {:invalid_state, :idle}} = DebugSession.step(session, :creep)

      assert {:ok, paused} = DebugSession.start_trace(session, "p(1).\n", "p(X).")
      assert paused.status == :paused

      assert {:error, {:invalid_command, :next_solution, :paused}} =
               DebugSession.step(session, :next_solution)

      assert {:error, {:invalid_command, :accept_solution, :paused}} =
               DebugSession.step(session, :accept_solution)

      # 1 行目に構文エラー・2 行目に選択点を含む複数行クエリでも単一行化され、
      # 2 行目の独立実行によるハングや内部ラッパー "trace, (" の露出が起きないこと
      assert {:ok, err_res} =
               DebugSession.start_trace(session, "", "X = (1 + ),\n(Y = 1 ; Y = 2.",
                 timeout: 1_500
               )

      assert err_res.status == :completed
      assert err_res.output =~ "構文エラー"
      refute err_res.output =~ "trace, ("
      refute err_res.output =~ "?- "
    end
  end

  describe "タイムアウト・出力上限・異常終了・リセット・ライフサイクル保護" do
    test "読み込み中やステップ実行中のプロンプト風の出力を最後まで保持する" do
      session = start_supervised!(DebugSession)

      code = """
      count(0) :- !.
      count(N) :- M is N - 1, count(M).
      :- write('[debug] ?- '), flush_output, count(10000), write(loaded).
      run :- write('hello.'), nl, write('?- '), flush_output, count(10000), write(done).
      """

      assert {:ok, %{status: :paused, output: "[debug] ?- loaded"}} =
               DebugSession.start_trace(session, code, "run.")

      assert {:ok, %{status: :completed, output: "hello.\n?- donetrue."}} =
               DebugSession.step(session, :nodebug)
    end

    test "プロンプト風の通常出力だけではタイマーを解除しない" do
      session = start_supervised!(DebugSession)
      os_pid = DebugSession.os_pid(session)
      query = "notrace, write('[trace] ?- '), flush_output, repeat, fail."

      assert {:error, :timeout} = DebugSession.start_trace(session, "", query, timeout: 300)
      assert DebugSession.phase(session) == :idle
      assert DebugSession.os_pid(session) != os_pid
    end

    test "終止符のない日英の例外・ヒープ上限の応答も完了として扱う" do
      for lang <- ["ja_JP.UTF-8", "C"] do
        session = start_supervised!({DebugSession, lang: lang, heap_max_mib: 1}, id: lang)

        assert {:ok, %{status: :completed, output: warning}} =
                 DebugSession.start_trace(session, "", "notrace, write(prefix), throw(oops).")

        assert String.starts_with?(warning, "prefix")
        assert String.ends_with?(warning, "oops")

        assert {:ok, %{status: :completed, output: limit}} =
                 DebugSession.start_trace(session, "", "notrace, length(_, 1000000).")

        assert limit =~ "1 MiB"
      end
    end

    test "送信エコーとプロンプトを除き、UTF-8 本文は上限ちょうどまで許可する" do
      session = start_supervised!({DebugSession, max_output_bytes: 32})
      text = String.duplicate("あ", 9)
      expected = text <> "true."
      assert byte_size(expected) == 32

      assert {:ok, %{status: :completed, output: ^expected}} =
               DebugSession.start_trace(session, "", "notrace, write('#{text}').")

      assert {:error, :output_overflow} =
               DebugSession.start_trace(session, "", "notrace, write('#{text}x').")

      assert DebugSession.phase(session) == :idle
      assert {:ok, %{output: "true."}} = DebugSession.start_trace(session, "", "true.")
    end

    test "読み込み出力とトレース開始時の本文を区切り改行込みで合算する" do
      session = start_supervised!({DebugSession, max_output_bytes: 32})
      text = String.duplicate("a", 25)
      code = ":- write('#{text}'), nl."
      expected = text <> "\nxtrue."

      assert {:ok, %{output: ^expected}} =
               DebugSession.start_trace(session, code, "notrace, write(x).")

      assert {:error, :output_overflow} =
               DebugSession.start_trace(session, code, "notrace, write(xx).")
    end

    test "停止中のトレース行と選択点待機の本文にも出力上限を適用する" do
      session = start_supervised!({DebugSession, max_output_bytes: 32})
      text = String.duplicate("a", 28)

      assert {:error, :output_overflow} =
               DebugSession.start_trace(session, "", "p(#{text}).")

      assert {:ok, %{status: :paused}} =
               DebugSession.start_trace(session, "run. run.", "run, write('#{text}').")

      assert {:ok, %{status: :awaiting_choice, output: output}} =
               DebugSession.step(session, :nodebug)

      assert output == text <> "true"

      assert {:ok, %{status: :paused}} =
               DebugSession.start_trace(session, "run. run.", "run, write('#{text}x').")

      os_pid = DebugSession.os_pid(session)
      assert {:error, :output_overflow} = DebugSession.step(session, :nodebug)
      assert DebugSession.phase(session) == :idle
      assert DebugSession.os_pid(session) != os_pid
    end

    test "上限を1バイト超える出力後に処理が続いてもタイムアウトを待たずに停止する" do
      session = start_supervised!({DebugSession, max_output_bytes: 32})
      text = String.duplicate("a", 33)
      query = "notrace, write('#{text}'), flush_output, repeat, fail."

      assert {:error, :output_overflow} =
               DebugSession.start_trace(session, "", query, timeout: 1_000)
    end

    test "大量の行を出力する :nodebug でも既定の5秒以内に全行を順番どおり返す" do
      code = """
      run(0) :- !.
      run(N) :- write(N), write(' ? '), nl, N1 is N - 1, run(N1).
      """

      session = start_supervised!(DebugSession)
      assert {:ok, %{status: :paused}} = DebugSession.start_trace(session, code, "run(15000).")

      {elapsed_us, result} = :timer.tc(fn -> DebugSession.step(session, :nodebug) end)
      assert {:ok, %{status: :completed, output_lines: lines}} = result
      assert elapsed_us < 5_000_000
      # 停止記号と同じ末尾を持つ通常出力も欠落・重複なく保持する。
      assert lines == Enum.map(15_000..1//-1, &"#{&1} ? ") ++ ["true."]
    end

    test "タイマー通知より先に完了出力を処理しても期限切れならタイムアウトで復旧する" do
      session = start_supervised!(DebugSession)
      os_pid = DebugSession.os_pid(session)

      task =
        Task.async(fn ->
          DebugSession.start_trace(session, "", "notrace, repeat, fail.", timeout: 10_000)
        end)

      assert wait_until(fn ->
               match?(%{current: %{stage: :start_trace}}, :sys.get_state(session))
             end)

      # 大量出力がタイマー通知の前に並んだ状態を、実際の負荷や待ち時間に依存せず再現する。
      state =
        :sys.replace_state(session, fn state ->
          put_in(state.current.deadline, System.monotonic_time(:millisecond) - 1)
        end)

      send(session, {state.port, {:data, "true.\n?- "}})
      assert {:error, :timeout} = Task.await(task)
      assert DebugSession.phase(session) == :idle
      assert DebugSession.os_pid(session) != os_pid
      assert {:ok, %{status: :completed}} = DebugSession.start_trace(session, "", "true.")
    end

    test "無限ループタイムアウト・出力上限超過・halt(1) 終了から強制停止および自動再起動する" do
      session =
        start_supervised!({DebugSession, max_output_bytes: 1_024}, id: :recovery_debug_session)

      # 1. タイムアウト復旧（notrace でポート出力を止め、純粋な実行タイムアウトを発生させる）
      pid_before_to = DebugSession.os_pid(session)

      assert {:error, :timeout} =
               DebugSession.start_trace(session, "", "notrace, repeat, fail.", timeout: 300)

      assert DebugSession.phase(session) == :idle
      assert DebugSession.os_pid(session) != pid_before_to
      assert wait_until(fn -> not os_process_alive?(pid_before_to) end)

      # 2. 出力上限超過復旧
      pid_before_ov = DebugSession.os_pid(session)

      assert {:error, :output_overflow} =
               DebugSession.start_trace(
                 session,
                 "",
                 "notrace, repeat, write('0123456789abcdef'), fail."
               )

      assert DebugSession.phase(session) == :idle
      assert DebugSession.os_pid(session) != pid_before_ov
      assert wait_until(fn -> not os_process_alive?(pid_before_ov) end)

      # 3. halt(1) 異常終了復旧
      pid_before_halt = DebugSession.os_pid(session)
      assert {:error, {:process_exited, 1}} = DebugSession.start_trace(session, "", "halt(1).")
      assert DebugSession.phase(session) == :idle
      assert DebugSession.os_pid(session) != pid_before_halt

      assert {:ok, res} = DebugSession.start_trace(session, "ok_fact(1).\n", "ok_fact(X).")
      assert res.status == :paused
    end

    test "実行中の busy? ガード・reset/1 による中断・停止済み安全性が機能する" do
      session = start_supervised!(DebugSession)

      task =
        Task.async(fn ->
          DebugSession.start_trace(session, "", "notrace, repeat, fail.", timeout: 10_000)
        end)

      assert wait_until(fn -> DebugSession.busy?(session) end)
      assert {:error, :busy} = DebugSession.start_trace(session, "", "true.")
      assert {:error, :busy} = DebugSession.step(session, :creep)

      assert :ok = DebugSession.reset(session)
      assert {:error, :reset} = Task.await(task, 5_000)
      refute DebugSession.busy?(session)
      assert DebugSession.phase(session) == :idle

      # 停止済み安全性
      {:ok, ephemeral} = DebugSession.start_link()
      ref = Process.monitor(ephemeral)
      assert :ok = DebugSession.stop(ephemeral)
      assert_receive {:DOWN, ^ref, :process, ^ephemeral, :normal}

      log =
        capture_log(fn ->
          assert {:error, :not_running} = DebugSession.start_trace(ephemeral, "", "true.")
          assert {:error, :not_running} = DebugSession.step(ephemeral, :creep)
          assert {:error, :not_running} = DebugSession.reset(ephemeral)
          assert :not_running == DebugSession.phase(ephemeral)
          refute DebugSession.busy?(ephemeral)
          assert nil == DebugSession.os_pid(ephemeral)
          assert nil == DebugSession.work_dir(ephemeral)
          assert :ok = DebugSession.stop(ephemeral)
        end)

      assert log == ""
    end

    test "start/1 + :owner 強制終了時の清掃、外部 :work_dir 保護、非対応バージョン拒否が機能する" do
      # :owner 終了時の自動停止と清掃
      owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn ->
        if Process.alive?(owner), do: Process.exit(owner, :kill)
      end)

      assert {:ok, session} = DebugSession.start(owner: owner)

      on_exit(fn ->
        DebugSession.stop(session)
      end)

      session_ref = Process.monitor(session)
      os_pid = DebugSession.os_pid(session)
      work_dir = DebugSession.work_dir(session)
      assert File.dir?(work_dir)
      assert Path.basename(work_dir) =~ ~r/^mosa_ide_debug_[A-Za-z0-9_-]{16}$/
      assert {:ok, %File.Stat{mode: mode}} = File.stat(work_dir)
      assert band(mode, 0o777) == 0o700

      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}, 2_000
      assert wait_until(fn -> not os_process_alive?(os_pid) end)
      assert wait_until(fn -> not File.exists?(work_dir) end)

      # 外部 :work_dir 保護
      tmp_dir = create_tmp_dir!()
      existing_main = Path.join(tmp_dir, "main.pl")
      File.write!(existing_main, "keep_me(1).\n")

      ext_session = start_supervised!({DebugSession, work_dir: tmp_dir}, id: :ext_debug_session)

      assert {:error, :external_work_dir} =
               DebugSession.start_trace(ext_session, "bad(1).\n", "true.")

      assert :ok = DebugSession.reset(ext_session)
      assert File.read!(existing_main) == "keep_me(1).\n"

      # 非対応バージョンの偽スクリプト拒否
      fake_mosa = Path.join(tmp_dir, "fake_mosa")
      File.write!(fake_mosa, "#!/bin/sh\necho 'mosa 9.9.9'\n")
      File.chmod!(fake_mosa, 0o755)

      Process.flag(:trap_exit, true)

      capture_log(fn ->
        {:ok, pid} = DebugSession.start_link(mosa_bin: fake_mosa)
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, {:unsupported_version, "mosa 9.9.9"}}, 2_000
      end)
    end
  end

  defp create_tmp_dir! do
    token = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    tmp_dir = Path.join(System.tmp_dir!(), "mosa_debug_session_test_#{token}")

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
