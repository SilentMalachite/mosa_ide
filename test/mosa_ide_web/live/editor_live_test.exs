defmodule MosaIdeWeb.EditorLiveTest do
  use MosaIdeWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias MosaIde.Session

  describe "エディタ画面の初期表示とマウント" do
    test "GET ~p\"/editor\" で HTTP 200 と lang=\"ja\" を返し、LiveView をマウントできること", %{
      conn: conn
    } do
      conn = get(conn, ~p"/editor")
      html = html_response(conn, 200)
      assert html =~ "Mosa-Prolog IDE"
      assert html =~ "エディタ"
      assert html =~ "待機中"

      doc = LazyHTML.from_document(html)
      assert doc |> LazyHTML.query("html") |> LazyHTML.attribute("lang") == ["ja"]

      {:ok, view, rendered_html} = live(conn, ~p"/editor")
      assert has_element?(view, "header")
      assert has_element?(view, "main")
      assert has_element?(view, "h1", "Mosa-Prolog ワークスペース")
      assert has_element?(view, "#editor-pane-heading", "コードエディタ（main.pl）")
      assert has_element?(view, "#query-pane-heading", "クエリ実行")
      assert has_element?(view, "#output-pane-heading", "出力結果")
      assert rendered_html =~ "parent(alice, bob)."
    end
  end

  describe "Monaco Editor の DOM 構成と毎文字送信の抑止" do
    test "phx-update=\"ignore\" と CodeEditorHook が設定され、data-change-event が空であること", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, ~p"/editor")

      assert has_element?(
               view,
               "#prolog-editor-container[phx-hook=\"MosaIdeWeb.EditorLive.PrologEditorPersistence\"][data-storage-key=\"mosa_ide:editor:main.pl\"]"
             )

      assert has_element?(view, "#prolog-editor-container [phx-update=\"ignore\"]")
      assert has_element?(view, "#prolog-editor-container [phx-hook=\"CodeEditorHook\"]")

      editor =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid=\"prolog-code-editor\"]")

      assert LazyHTML.attribute(editor, "data-path") == ["main.pl"]
      assert LazyHTML.attribute(editor, "data-change-event") == [""]

      [value] = LazyHTML.attribute(editor, "data-value")
      assert value =~ "grandparent(X, Z) :-"

      [opts_json] = LazyHTML.attribute(editor, "data-opts")
      opts = Jason.decode!(opts_json)
      assert opts["language"] == "plaintext"
      assert opts["automaticLayout"] == true
      assert opts["wordWrap"] == "on"
      assert opts["minimap"] == %{"enabled" => false}
    end
  end

  describe "クエリ入力欄・出力パネルとアクセシビリティ属性" do
    test "ラベル関連付け・入力支援無効化属性・maxlength・隠しコード欄・ボタン種別・ログ領域が正しく設定されていること", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, ~p"/editor")

      assert has_element?(view, "#session-status-badge")
      assert has_element?(view, "form#query-form")

      assert has_element?(
               view,
               "input#prolog-code[type=\"hidden\"][name=\"query[code]\"][phx-update=\"ignore\"]"
             )

      assert has_element?(view, "label[for=\"prolog-query\"]", "Prolog クエリ")
      assert has_element?(view, "input#prolog-query[name=\"query[expression]\"]")

      assert has_element?(
               view,
               "button#run-query-button[type=\"submit\"][aria-busy=\"false\"]",
               "実行"
             )

      assert has_element?(view, "button#reset-session-button[type=\"button\"]", "停止 / リセット")
      assert has_element?(view, "button#clear-output-button[type=\"button\"]", "クリア")

      assert has_element?(
               view,
               "#output-panel[phx-hook=\"MosaIdeWeb.EditorLive.OutputAutoScroll\"][role=\"log\"][aria-live=\"polite\"][aria-atomic=\"false\"][aria-busy=\"false\"]"
             )

      assert has_element?(
               view,
               "#output-empty-state",
               "クエリを入力して「実行」を押すと、ここに結果が表示されます。"
             )

      doc = LazyHTML.from_fragment(html)
      input = LazyHTML.query(doc, "input#prolog-query")
      code_input = LazyHTML.query(doc, "input#prolog-code")

      assert LazyHTML.attribute(input, "autocomplete") == ["off"]
      assert LazyHTML.attribute(input, "autocorrect") == ["off"]
      assert LazyHTML.attribute(input, "autocapitalize") == ["none"]
      assert LazyHTML.attribute(input, "spellcheck") == ["false"]
      assert LazyHTML.attribute(input, "enterkeyhint") == ["send"]
      assert LazyHTML.attribute(input, "maxlength") == ["4096"]
      assert LazyHTML.attribute(input, "aria-describedby") == ["prolog-query-hint"]

      [initial_hidden_code] = LazyHTML.attribute(code_input, "value")
      assert initial_hidden_code =~ "grandparent(X, Z) :-"
    end
  end

  describe "入力検証と耐障害性" do
    test "空入力エラー・出力クリア後もエディタの DOM ID が不変で再マウントされないこと", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      # 空白のみのクエリ送信でエラーガイドが表示され、同時に送った有効なコードは保持されること
      edited_code = "edited_fact(1).\n"

      render_hook(view, "run_query", %{"query" => %{"expression" => "   ", "code" => edited_code}})

      assert has_element?(view, "#output-entry-1", "クエリを入力してください（例: X = hello.）。")
      refute has_element?(view, "#output-empty-state")
      assert extract_editor_ids(render(view)) == initial_ids

      # サーバー側の最新コードは保持しつつ、隠し入力欄の DOM は初期値のまま再送しないこと
      assert :sys.get_state(view.pid).socket.assigns.code == edited_code

      [hidden_code] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("input#prolog-code")
        |> LazyHTML.attribute("value")

      assert hidden_code =~ "grandparent(X, Z) :-"

      # クリアボタンで出力パネルが初期案内へ戻ること
      view
      |> element("#clear-output-button")
      |> render_click()

      refute has_element?(view, "#output-entry-1")
      assert has_element?(view, "#output-empty-state")
      assert extract_editor_ids(render(view)) == initial_ids
    end

    test "不正・欠損ペイロードを受信してもクラッシュせず、各回個別にエラー出力されエディタ DOM ID が維持されること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      invalid_payloads = [
        %{},
        %{"query" => %{}},
        %{"query" => %{"expression" => 123}},
        %{"query" => %{"expression" => "X = 1.", "code" => 123}}
      ]

      for {invalid_payload, index} <- Enum.with_index(invalid_payloads, 1) do
        render_hook(view, "run_query", invalid_payload)
        assert has_element?(view, "#output-entry-#{index}", "不正なクエリ入力を受信しました。")
        assert extract_editor_ids(render(view)) == initial_ids
      end
    end

    test "未知のイベントを受信してもクラッシュせず警告ログを記録して無視すること", %{conn: conn} do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      log =
        capture_log(fn ->
          render_hook(view, "unknown_event", %{"foo" => "bar"})
        end)

      assert log =~ "未知のイベントを受信しました"
      assert has_element?(view, "#output-empty-state")
      assert extract_editor_ids(render(view)) == initial_ids
    end

    test "クエリ文字数上限（4096文字）超過時はエラーを表示し、過大入力をフォームへ保持しないこと", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      oversized = String.duplicate("a", 4_097)
      render_hook(view, "run_query", %{"query" => %{"expression" => oversized}})

      assert has_element?(view, "#output-entry-1", "クエリが長すぎます（最大 4096 文字まで）。")

      value =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("input#prolog-query")
        |> LazyHTML.attribute("value")

      assert value == ["grandparent(alice, Who)."]
    end

    test "クエリのバイト数上限（64 KB）超過時は文字数以内でもデータサイズ上限エラーを表示すること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      # 1 書記素クラスタだが 65,539 バイト（64 KB 超）になる結合文字列
      oversized_bytes = "a" <> String.duplicate("\u0301", 32_769)
      assert String.length(oversized_bytes) == 1
      assert byte_size(oversized_bytes) > 65_536

      render_hook(view, "run_query", %{"query" => %{"expression" => oversized_bytes}})

      assert has_element?(
               view,
               "#output-entry-1",
               "クエリのデータサイズが大きすぎます（最大 64 KB まで）。"
             )

      value =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("input#prolog-query")
        |> LazyHTML.attribute("value")

      assert value == ["grandparent(alice, Who)."]
    end

    test "コードサイズ上限（256 KB）超過時はエラーを表示し、過大コードを保持しないこと", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      oversized_code = String.duplicate("a", 262_145)

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "X = 1.", "code" => oversized_code}
      })

      assert has_element?(
               view,
               "#output-entry-1",
               "コードのデータサイズが大きすぎます（最大 256 KB まで）。"
             )

      stored_code = :sys.get_state(view.pid).socket.assigns.code
      assert byte_size(stored_code) < 262_144
      assert stored_code =~ "grandparent(X, Z) :-"
    end

    test "出力履歴が 100 件を超えた場合、古いエントリから除去され最新 100 件のみ保持されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      for _i <- 1..105 do
        render_hook(view, "run_query", %{"query" => %{"expression" => "   "}})
      end

      rendered = render(view)

      items =
        rendered
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#output-list > li")

      assert Enum.count(items) == 100
      refute has_element?(view, "#output-entry-1")
      refute has_element?(view, "#output-entry-5")
      assert has_element?(view, "#output-entry-6")
      assert has_element?(view, "#output-entry-105")
    end
  end

  describe "MosaIde.Session 連携（コード読み込み・クエリ実行・リセット）" do
    @describetag :requires_mosa

    test "初期サンプルコードの読み込みと grandparent/2 クエリの実行結果がリアルタイムに表示されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      assert has_element?(view, "#session-status-badge", "待機中")
      refute has_element?(view, "#session-error-banner")

      view
      |> form("#query-form", query: %{expression: "grandparent(alice, Who)."})
      |> render_submit()

      rendered = render_async(view, 5_000)
      assert rendered =~ "?- grandparent(alice, Who)."
      assert rendered =~ "Who = charlie."
      assert has_element?(view, "#output-entry-1", "Who = charlie.")
      assert has_element?(view, "#session-status-badge", "待機中")
      refute has_element?(view, "#output-empty-state")
    end

    test "エディタコードの変更・日本語UTF-8・述語の置換および削除が再読み込みで反映されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      first_code = """
      挨拶(こんにちは).
      数値(10).
      """

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "挨拶(X).", "code" => first_code}
      })

      assert render_async(view, 5_000) =~ "X = こんにちは."

      # 述語を差し替え、旧述語（数値/1）を削除したコードで再実行する
      second_code = """
      挨拶(こんばんは).
      """

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "挨拶(Y).", "code" => second_code}
      })

      assert render_async(view, 5_000) =~ "Y = こんばんは."

      # 削除した旧述語がセッション上に残っていないこと
      render_hook(view, "run_query", %{
        "query" => %{"expression" => "数値(N).", "code" => second_code}
      })

      third_rendered = render_async(view, 5_000)
      assert third_rendered =~ "existence_error"
      refute third_rendered =~ "N = 10."
    end

    test "コード内の構文エラー時にエラー表示され、エディタ DOM ID が不変のまま修正後の再実行で復帰すること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      broken_code = "broken(a, b\n"

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "broken(a, X).", "code" => broken_code}
      })

      rendered_error = render_async(view, 5_000)
      assert rendered_error =~ "コードの読み込みエラー:"
      assert has_element?(view, "#output-entry-1.border-error\\/40")
      assert extract_editor_ids(rendered_error) == initial_ids

      fixed_code = "broken(a, fixed_ok).\n"

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "broken(a, X).", "code" => fixed_code}
      })

      rendered_ok = render_async(view, 5_000)
      assert rendered_ok =~ "X = fixed_ok."
      assert extract_editor_ids(rendered_ok) == initial_ids
    end

    test "クエリ正規化エラーとディレクティブ出力付きコード実行が正しく表示されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      # 複数ゴールエラー
      render_hook(view, "run_query", %{"query" => %{"expression" => "X = 1. Y = 2."}})
      assert render_async(view, 5_000) =~ "1 回の実行につき 1 つのクエリ（ゴール）のみ指定できます。"

      # 未閉じ引用符エラー
      render_hook(view, "run_query", %{"query" => %{"expression" => "X = 'abc"}})
      _ = render_async(view, 5_000)

      assert has_element?(
               view,
               "#output-entry-2",
               ~s(クエリ内の引用符（' または "）が閉じられていません。)
             )

      # 読み込み時ディレクティブ（:- write/1）の出力とクエリ結果の両方が表示されること
      code_with_directive = """
      :- write(init_ok), nl.
      val(42).
      """

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "val(V).", "code" => code_with_directive}
      })

      rendered = render_async(view, 5_000)
      assert rendered =~ "[読み込み出力]"
      assert rendered =~ "init_ok"
      assert rendered =~ "V = 42."
    end

    test "assertz/1 で追加した動的ファクトが「停止 / リセット」で消去され、クリアも機能すること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      render_hook(view, "run_query", %{"query" => %{"expression" => "assertz(temp_fact(ok))."}})
      assert render_async(view, 5_000) =~ "true."

      render_hook(view, "run_query", %{"query" => %{"expression" => "temp_fact(X)."}})
      assert render_async(view, 5_000) =~ "X = ok."

      # リセット実行で出力が初期化され、動的ファクトも消滅していること
      view |> element("#reset-session-button") |> render_click()
      assert has_element?(view, "#output-empty-state")
      assert has_element?(view, "#session-status-badge", "待機中")

      render_hook(view, "run_query", %{"query" => %{"expression" => "temp_fact(X)."}})
      after_reset = render_async(view, 5_000)
      assert after_reset =~ "existence_error"
      refute after_reset =~ "X = ok."

      # クリアボタンで再び空状態に戻ること
      view |> element("#clear-output-button") |> render_click()
      assert has_element?(view, "#output-empty-state")
    end

    test "無限ループ実行中にステータスが実行中となり、二重実行拒否と「停止 / リセット」による即座の中断・復旧ができること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      view
      |> form("#query-form", query: %{expression: "repeat, fail."})
      |> render_submit()

      assert has_element?(view, "#session-status-badge", "実行中...")
      assert has_element?(view, "#run-query-button[disabled][aria-busy=\"true\"]", "実行中...")
      assert has_element?(view, "#output-panel[aria-busy=\"true\"]")

      # 実行中の二重送信はエラーメッセージを出して拒否されること
      render_hook(view, "run_query", %{"query" => %{"expression" => "X = 1."}})

      assert has_element?(
               view,
               "#output-panel",
               "現在クエリを実行中です。完了を待つか「停止 / リセット」を押してください。"
             )

      # タイムアウトを待たず即座に停止・リセットして復帰できること
      view |> element("#reset-session-button") |> render_click()

      assert has_element?(view, "#session-status-badge", "待機中")
      refute has_element?(view, "#run-query-button[disabled]")
      assert has_element?(view, "#run-query-button[aria-busy=\"false\"]")
      assert has_element?(view, "#output-panel[aria-busy=\"false\"]")
      assert has_element?(view, "#output-empty-state")
      assert render(view) =~ "実行を中断し、Mosa セッションをリセットしました。"

      # 次のクエリ実行時に古いフラッシュ通知が消去され、結果が表示されること
      render_hook(view, "run_query", %{"query" => %{"expression" => "X = recovered."}})
      rendered_after_run = render_async(view, 5_000)
      assert rendered_after_run =~ "X = recovered."
      refute rendered_after_run =~ "実行を中断し、Mosa セッションをリセットしました。"
    end

    test "Session プロセスが予期せず強制終了しても原因を保持し、実行中クラッシュも含め「停止 / リセット」で復旧できること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      session_pid = :sys.get_state(view.pid).socket.assigns.session_pid
      assert is_pid(session_pid)
      session_ref = Process.monitor(session_pid)

      capture_log(fn ->
        Process.exit(session_pid, :kill)
        assert_receive {:DOWN, ^session_ref, :process, ^session_pid, :killed}, 2_000
        assert wait_until(fn -> has_element?(view, "#session-error-banner") end)
      end)

      assert Process.alive?(view.pid)
      assert has_element?(view, "#session-status-badge", "エラー")
      assert has_element?(view, "#session-error-banner", "Mosa セッションが強制終了されました")
      assert extract_editor_ids(render(view)) == initial_ids

      # 停止状態でクエリ送信しても暗黙再起動せず、根本原因と送信済みコードを保持すること
      kept_code = "kept_fact(ok).\n"

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "kept_fact(X).", "code" => kept_code}
      })

      assert :sys.get_state(view.pid).socket.assigns.session_pid == nil
      assert :sys.get_state(view.pid).socket.assigns.code == kept_code
      assert has_element?(view, "#session-error-banner", "Mosa セッションが強制終了されました")
      assert has_element?(view, "#output-entry-1", "Mosa セッションが強制終了されました")

      [hidden_code] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("input#prolog-code")
        |> LazyHTML.attribute("value")

      assert hidden_code =~ "grandparent(X, Z) :-"

      # リセットボタンで新セッションが起動し、エラーバナー解消と成功フラッシュ表示が行われること
      view |> element("#reset-session-button") |> render_click()

      new_session_pid = :sys.get_state(view.pid).socket.assigns.session_pid
      assert is_pid(new_session_pid)
      assert new_session_pid != session_pid
      refute has_element?(view, "#session-error-banner")
      assert has_element?(view, "#session-status-badge", "待機中")
      assert render(view) =~ "Mosa セッションをリセットしました。"

      # 成功フラッシュ表示中に Session が強制終了した場合、矛盾する成功フラッシュが消去されること
      idle_crash_ref = Process.monitor(new_session_pid)

      capture_log(fn ->
        Process.exit(new_session_pid, :kill)
        assert_receive {:DOWN, ^idle_crash_ref, :process, ^new_session_pid, :killed}, 2_000
        assert wait_until(fn -> has_element?(view, "#session-error-banner") end)
      end)

      refute render(view) =~ "Mosa セッションをリセットしました。"
      assert has_element?(view, "#session-error-banner", "Mosa セッションが強制終了されました")

      # 再度リセットして無限ループを実行し、実行中クラッシュからの安全なエラー遷移と再復旧を検証する
      view |> element("#reset-session-button") |> render_click()
      running_session_pid = :sys.get_state(view.pid).socket.assigns.session_pid
      assert is_pid(running_session_pid)

      view
      |> form("#query-form", query: %{expression: "repeat, fail."})
      |> render_submit()

      assert has_element?(view, "#session-status-badge", "実行中...")
      running_session_ref = Process.monitor(running_session_pid)

      capture_log(fn ->
        Process.exit(running_session_pid, :kill)

        assert_receive {:DOWN, ^running_session_ref, :process, ^running_session_pid, :killed},
                       2_000

        assert wait_until(fn ->
                 has_element?(view, "#session-error-banner") and
                   not has_element?(view, "#output-empty-state")
               end)
      end)

      assert has_element?(view, "#session-status-badge", "エラー")
      assert has_element?(view, "#session-error-banner", "Mosa セッションが強制終了されました")
      assert has_element?(view, "#run-query-button[aria-busy=\"false\"]")

      # :DOWN と handle_async の到着順序に依存せず、どちらのエラー表示経路でも適切に出力されていること
      output_text =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#output-panel")
        |> LazyHTML.text()

      assert output_text =~ "Mosa セッションが強制終了されました" or
               output_text =~ "Mosa セッションが停止しています"

      view |> element("#reset-session-button") |> render_click()
      refute has_element?(view, "#session-error-banner")
      assert has_element?(view, "#session-status-badge", "待機中")

      render_hook(view, "run_query", %{"query" => %{"expression" => "X = back_online."}})
      assert render_async(view, 5_000) =~ "X = back_online."
    end

    test "各イベント実行後もエディタ DOM ID が不変であり、LiveView 終了時に Session と mosa プロセスが確実に片付くこと", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      view
      |> form("#query-form", query: %{expression: "X = 1."})
      |> render_submit()

      assert extract_editor_ids(render_async(view, 5_000)) == initial_ids

      view |> element("#clear-output-button") |> render_click()
      assert extract_editor_ids(render(view)) == initial_ids

      view |> element("#reset-session-button") |> render_click()
      assert extract_editor_ids(render(view)) == initial_ids

      session_pid = :sys.get_state(view.pid).socket.assigns.session_pid
      os_pid = Session.os_pid(session_pid)
      work_dir = Session.work_dir(session_pid)
      assert is_integer(os_pid)
      assert is_binary(work_dir)
      assert File.dir?(work_dir)

      session_ref = Process.monitor(session_pid)
      GenServer.stop(view.pid, :normal)

      assert_receive {:DOWN, ^session_ref, :process, ^session_pid, :normal}, 2_000
      assert wait_until(fn -> not os_process_alive?(os_pid) end)
      assert wait_until(fn -> not File.exists?(work_dir) end)
    end
  end

  defp extract_editor_ids(html) do
    doc = LazyHTML.from_fragment(html)

    wrapper_ids =
      doc
      |> LazyHTML.query("#prolog-editor-container [phx-update=\"ignore\"]")
      |> LazyHTML.attribute("id")

    editor_ids =
      doc
      |> LazyHTML.query("[data-testid=\"prolog-code-editor\"]")
      |> LazyHTML.attribute("id")

    {wrapper_ids, editor_ids}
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
