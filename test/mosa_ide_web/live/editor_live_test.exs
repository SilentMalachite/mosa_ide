defmodule MosaIdeWeb.EditorLiveTest do
  use MosaIdeWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias MosaIde.{BuildArtifactStore, DebugSession, Session}
  alias MosaIdeWeb.EditorComponents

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
      assert doc |> LazyHTML.query("title") |> LazyHTML.text() == "エディタ · Mosa-Prolog IDE"

      {:ok, view, rendered_html} = live(conn, ~p"/editor")
      assert has_element?(view, "#client-error", "サーバーとの接続が切れました")
      assert has_element?(view, "#server-error", "サーバーでエラーが発生しました")

      for {theme, label} <- [
            {"system", "システム設定に合わせる"},
            {"light", "ライトテーマに切り替える"},
            {"dark", "ダークテーマに切り替える"}
          ] do
        assert has_element?(
                 view,
                 "button[type='button'][data-phx-theme='#{theme}'][aria-label='#{label}']"
               )
      end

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

    test "不正 UTF-8 やヌルバイトを含むクエリ・コード送信時にクラッシュせず既存の入力状態を保持すること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      # run_query: 不正 UTF-8 クエリ・ヌルバイトクエリ・不正 UTF-8 コード・ヌルバイトコード
      render_hook(view, "run_query", %{"query" => %{"expression" => <<"X = ", 0xFF, ".">>}})
      assert has_element?(view, "#output-entry-1", "無効な UTF-8 文字列が含まれています。")

      render_hook(view, "run_query", %{"query" => %{"expression" => "X = 'a\0b'."}})
      assert has_element?(view, "#output-entry-2", "クエリに利用できない制御文字が含まれています。")

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "X = 1.", "code" => <<"p(1).", 0xFF>>}
      })

      assert has_element?(view, "#output-entry-3", "無効な UTF-8 文字列が含まれています。")

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "X = 1.", "code" => "p(1).\0"}
      })

      assert has_element?(view, "#output-entry-4", "ソースコードに利用できない制御文字が含まれています。")

      # start_debug: 不正 UTF-8・ヌルバイトでもクラッシュせずエラー表示すること
      render_hook(view, "start_debug", %{"debug" => %{"expression" => <<"p(", 0xFF, ").">>}})
      assert has_element?(view, "#debug-error-alert", "無効な UTF-8 文字列が含まれています。")

      render_hook(view, "start_debug", %{"debug" => %{"expression" => "p('a\0b')."}})
      assert has_element?(view, "#debug-error-alert", "クエリに利用できない制御文字が含まれています。")

      # run_tests: 不正 UTF-8・ヌルバイトコードでエラー表示し既存コードを汚染しないこと
      render_hook(view, "run_tests", %{
        "test_run" => %{"code" => <<"test(a, true, true).", 0xFF>>}
      })

      assert has_element?(view, "#test-error-alert", "無効な UTF-8 文字列が含まれています。")

      render_hook(view, "run_tests", %{"test_run" => %{"code" => "test(a, true, true).\0"}})
      assert has_element?(view, "#test-error-alert", "ソースコードに利用できない制御文字が含まれています。")

      # すべての不正送信後も LiveView が生存し、初期フォーム値・有効な @code・エディタ DOM ID が維持されること
      assert Process.alive?(view.pid)
      assert :sys.get_state(view.pid).socket.assigns.code =~ "grandparent(X, Z) :-"

      value =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("input#prolog-query")
        |> LazyHTML.attribute("value")

      assert value == ["grandparent(alice, Who)."]
      assert extract_editor_ids(render(view)) == initial_ids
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

    test "セッションの起動・再起動エラー理由が生のタプルではなく日本語メッセージでバナー表示されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      # テスト中に元の Session プロセスが残留しないよう先に停止しておく
      if old_pid = :sys.get_state(view.pid).socket.assigns.session_pid do
        Session.stop(old_pid)
      end

      cases = [
        {{:work_dir_error, :eacces}, "セッション用一時ディレクトリの作成に失敗しました: :eacces"},
        {{:invalid_work_dir, "/tmp/missing_dir"}, "セッションの作業ディレクトリが見つかりません: /tmp/missing_dir"},
        {{:spawn_failed, :enoent}, "mosa プロセスの起動に失敗しました: :enoent"},
        {{:startup_exited, 2}, "mosa が起動途中で終了しました（終了コード: 2）。"},
        {:startup_output_overflow, "mosa の起動出力サイズが上限を超過したため中断しました。"},
        {{:restart_failed, {:startup_exited, 2}},
         "Mosa セッションの再起動に失敗しました（mosa が起動途中で終了しました（終了コード: 2））。"}
      ]

      capture_log(fn ->
        for {reason, expected_message} <- cases do
          fake_pid = spawn(fn -> :ok end)
          fake_ref = make_ref()

          :sys.replace_state(view.pid, fn state ->
            socket = %{
              state.socket
              | assigns: %{
                  state.socket.assigns
                  | session_pid: fake_pid,
                    session_ref: fake_ref,
                    status: :idle,
                    session_error: nil
                }
            }

            %{state | socket: socket}
          end)

          send(view.pid, {:DOWN, fake_ref, :process, fake_pid, reason})

          assert has_element?(view, "#session-status-badge", "エラー")
          assert has_element?(view, "#session-error-banner", expected_message)
        end
      end)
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

    test "末尾が空白の文字コードを実行後も入力欄に保持し、そのまま再実行できる", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor")
      query = "X is 0' "

      view |> form("#query-form", query: %{expression: query}) |> render_submit()
      html = render_async(view, 5_000)
      assert has_element?(view, "#output-entry-1", "X = 32.")

      input = html |> LazyHTML.from_fragment() |> LazyHTML.query("#prolog-query")
      assert LazyHTML.attribute(input, "value") == [query]

      view |> form("#query-form") |> render_submit()
      render_async(view, 5_000)
      assert has_element?(view, "#output-entry-2", "X = 32.")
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

      # 受理できないクエリでは、読み込み時の副作用も発生させない。
      render_hook(view, "run_query", %{
        "query" => %{"expression" => "X = 1. Y = 2.", "code" => ":- assertz(unexpected_load)."}
      })

      assert render_async(view, 5_000) =~ "1 回の実行につき 1 つのクエリ（ゴール）のみ指定できます。"
      session = :sys.get_state(view.pid).socket.assigns.session_pid
      assert {:ok, "false."} = Session.query(session, "current_predicate(unexpected_load/0).")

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

      # 実行中の二重送信（非空・空白クエリとも）は副作用なしでエラーメッセージを出して拒否されること
      code_before_reject = :sys.get_state(view.pid).socket.assigns.code

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "X = 1.", "code" => "ignored_during_running(1).\n"}
      })

      assert has_element?(
               view,
               "#output-entry-1",
               "現在クエリを実行中です。完了を待つか「停止 / リセット」を押してください。"
             )

      render_hook(view, "run_query", %{
        "query" => %{"expression" => "   ", "code" => "ignored_during_running(2).\n"}
      })

      assert has_element?(
               view,
               "#output-entry-2",
               "現在クエリを実行中です。完了を待つか「停止 / リセット」を押してください。"
             )

      assert :sys.get_state(view.pid).socket.assigns.code == code_before_reject

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("input#prolog-query")
             |> LazyHTML.attribute("value") == ["repeat, fail."]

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

  describe "テストランナーパネル UI と入力検証" do
    test "タブリスト・テスト実行フォーム・初期空状態が表示されアクセシビリティ属性が正しいこと", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, ~p"/editor")

      assert has_element?(
               view,
               "h2#results-pane-heading",
               "出力結果・テスト結果・デバッガ・ビルド"
             )

      assert has_element?(
               view,
               "#results-tablist[role=\"tablist\"][aria-label=\"結果表示の切り替え\"][phx-hook=\"MosaIdeWeb.EditorLive.ResultsTabList\"]"
             )

      assert has_element?(
               view,
               "button#tab-output[type=\"button\"][role=\"tab\"][tabindex=\"0\"][aria-selected=\"true\"][aria-controls=\"output-tabpanel\"]"
             )

      assert has_element?(
               view,
               "button#tab-tests[type=\"button\"][role=\"tab\"][tabindex=\"-1\"][aria-selected=\"false\"][aria-controls=\"test-runner-panel\"]",
               "テスト結果"
             )

      assert has_element?(
               view,
               "#output-tabpanel[role=\"tabpanel\"][aria-labelledby=\"tab-output\"]"
             )

      assert has_element?(view, "#output-panel[role=\"log\"][tabindex=\"0\"]")

      refute has_element?(view, "#output-tabpanel[hidden]")

      assert has_element?(view, "form#test-runner-form")

      assert has_element?(
               view,
               "input#test-code[type=\"hidden\"][name=\"test_run[code]\"][phx-update=\"ignore\"]"
             )

      assert has_element?(
               view,
               "button#run-tests-button[type=\"submit\"][aria-busy=\"false\"]",
               "テスト実行"
             )

      assert has_element?(view, "button#clear-output-button")
      refute has_element?(view, "button#clear-test-results-button")

      assert has_element?(
               view,
               "#test-runner-panel[role=\"tabpanel\"][tabindex=\"0\"][aria-labelledby=\"tab-tests\"][aria-busy=\"false\"][hidden]"
             )

      assert has_element?(view, "#test-empty-state")
      refute has_element?(view, "#test-tab-badge")

      [initial_test_code] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("input#test-code")
        |> LazyHTML.attribute("value")

      assert initial_test_code =~ "grandparent(X, Z) :-"
    end

    test "タブ切替・クリアボタン切替・クエリ実行時の出力タブ復帰が正しく機能し、エディタ DOM ID が保持されること",
         %{
           conn: conn
         } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      render_hook(view, "run_query", %{"query" => %{"expression" => "   "}})
      assert has_element?(view, "#output-entry-1", "クエリを入力してください（例: X = hello.）。")

      view |> element("#tab-tests") |> render_click()

      assert has_element?(view, "button#tab-output[tabindex=\"-1\"][aria-selected=\"false\"]")
      assert has_element?(view, "button#tab-tests[tabindex=\"0\"][aria-selected=\"true\"]")
      assert has_element?(view, "#output-tabpanel[hidden]")
      refute has_element?(view, "#test-runner-panel[hidden]")
      refute has_element?(view, "button#clear-output-button")
      assert has_element?(view, "button#clear-test-results-button")
      assert extract_editor_ids(render(view)) == initial_ids

      # 未知のタブ名が渡されても状態を壊さず維持すること
      render_hook(view, "switch_tab", %{"tab" => "unknown_tab"})
      assert has_element?(view, "button#tab-tests[aria-selected=\"true\"]")

      # テストタブでエラー表示中もヘッダーのクリアボタンで空状態へ戻せること
      render_hook(view, "run_tests", %{})
      assert has_element?(view, "#test-error-alert")
      view |> element("#clear-test-results-button") |> render_click()
      refute has_element?(view, "#test-error-alert")
      assert has_element?(view, "#test-empty-state")

      # テストタブ表示中にクエリを実行（または空クエリ送信）すると自動で出力タブへ復帰すること
      render_hook(view, "run_query", %{"query" => %{"expression" => "   "}})
      assert has_element?(view, "button#tab-output[tabindex=\"0\"][aria-selected=\"true\"]")
      refute has_element?(view, "#output-tabpanel[hidden]")
      assert has_element?(view, "#output-entry-1", "クエリを入力してください（例: X = hello.）。")
      assert has_element?(view, "#output-entry-2", "クエリを入力してください（例: X = hello.）。")
      assert has_element?(view, "button#clear-output-button")
      refute has_element?(view, "button#clear-test-results-button")
      assert extract_editor_ids(render(view)) == initial_ids
    end

    test "run_tests への不正・欠損ペイロードとコードサイズ上限超過時にクラッシュせずエラー表示すること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      for invalid_payload <- [%{}, %{"test_run" => %{"code" => 123}}] do
        render_hook(view, "run_tests", invalid_payload)

        assert has_element?(
                 view,
                 "#test-error-alert",
                 "不正なテスト実行リクエストを受信しました。"
               )

        assert has_element?(view, "button#tab-tests[aria-selected=\"true\"]")
        assert extract_editor_ids(render(view)) == initial_ids
      end

      oversized_code = String.duplicate("a", 262_145)

      render_hook(view, "run_tests", %{"test_run" => %{"code" => oversized_code}})

      assert has_element?(
               view,
               "#test-error-alert",
               "コードのデータサイズが大きすぎます（最大 256 KB まで）。"
             )

      stored_code = :sys.get_state(view.pid).socket.assigns.code
      assert byte_size(stored_code) < 262_144
      assert stored_code =~ "grandparent(X, Z) :-"
      assert extract_editor_ids(render(view)) == initial_ids
    end
  end

  describe "テストランナー連携（mosatest）" do
    @describetag :requires_mosatest

    test "全件合格する test/3 コード（日本語テスト含む）で「合格」バッジと結果サマリーが表示されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      passing_code = """
      parent(alice, bob).
      parent(bob, charlie).
      grandparent(X, Z) :- parent(X, Y), parent(Y, Z).

      test(grandparent_ok, grandparent(alice, charlie), true).
      test('日本語テスト', grandparent(alice, Who), solutions([Who = charlie])).
      """

      render_hook(view, "run_tests", %{"test_run" => %{"code" => passing_code}})

      rendered = render_async(view, 10_000)
      assert rendered =~ "すべてのテストが合格しました。"
      assert has_element?(view, "button#tab-tests[aria-selected=\"true\"]")
      assert has_element?(view, "#test-tab-badge", "合格")
      assert has_element?(view, "#test-result-status-badge", "合格")

      assert has_element?(
               view,
               "#test-result-summary[role=\"status\"]",
               "すべてのテストが合格しました。"
             )

      refute has_element?(view, "#test-failure-list")
      refute has_element?(view, "#test-stderr-section")
      refute has_element?(view, "#test-error-alert")

      # UI に不要な巨大フィールド（stderr / raw_output）を assigns へ重複保持していないこと
      stored_result = :sys.get_state(view.pid).socket.assigns.test_result
      refute Map.has_key?(stored_result, :stderr)
      refute Map.has_key?(stored_result, :raw_output)
    end

    test "合格と不合格の混在および標準出力を含むテストで失敗リストと標準出力が表示され、クリアできること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      mixed_code = """
      run_log(Name) :- write(user_output, ran(Name)), nl(user_output).

      test(pass_case, run_log(a), true).
      test(fail_case, (run_log(b), fail), true).
      test(wrong_sol, (X = 1), solutions([X = 2])).
      """

      render_hook(view, "run_tests", %{"test_run" => %{"code" => mixed_code}})

      rendered = render_async(view, 10_000)
      assert rendered =~ "2 件のテスト失敗またはエラーがあります。"
      assert has_element?(view, "#test-tab-badge", "失敗 (2件)")
      assert has_element?(view, "#test-result-status-badge", "失敗 (2件)")
      assert has_element?(view, "#test-failure-list")
      assert has_element?(view, "#test-failure-entry-1", "run_log(b)")
      assert has_element?(view, "#test-failure-entry-2", "X=1")
      assert has_element?(view, "#test-stdout-body", "ran(a)")
      assert has_element?(view, "#test-stdout-body", "ran(b)")
      refute has_element?(view, "#test-stderr-section")

      view |> element("#clear-test-results-button") |> render_click()

      refute has_element?(view, "#test-result-container")
      refute has_element?(view, "#test-tab-badge")
      assert has_element?(view, "#test-empty-state")
    end

    test "user_error への標準エラー出力があるテスト（合格・失敗混在含む）で標準エラー出力セクションが表示されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      # 合格テストでも user_error 出力があれば標準エラー出力セクションに表示されること
      pass_with_stderr_code = """
      test(pass_stderr, (write(user_error, 'stderr diagnostic line'), nl(user_error)), true).
      """

      render_hook(view, "run_tests", %{"test_run" => %{"code" => pass_with_stderr_code}})
      _ = render_async(view, 10_000)

      assert has_element?(view, "#test-result-status-badge", "合格")
      assert has_element?(view, "#test-stderr-section")
      assert has_element?(view, "#test-stderr-body", "stderr diagnostic line")

      # 失敗行と偽の試験なし文言・追加エラー出力が混在しても :failed となり未抽出行が標準エラー出力に表示されること
      fail_with_extra_stderr_code = """
      test(fail_stderr, (
        write(user_error, 'mosatest: main.pl に試験がありません'), nl(user_error),
        write(user_error, 'extra error detail'), nl(user_error),
        fail
      ), true).
      """

      render_hook(view, "run_tests", %{"test_run" => %{"code" => fail_with_extra_stderr_code}})
      _ = render_async(view, 10_000)

      assert has_element?(view, "#test-result-status-badge", "失敗 (1件)")
      assert has_element?(view, "#test-failure-entry-1")
      assert has_element?(view, "#test-stderr-section")
      assert has_element?(view, "#test-stderr-body", "extra error detail")
    end

    test "test/3 を含まない初期コードでフォーム送信すると「テストなし」とガイドが表示されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      view
      |> form("#test-runner-form")
      |> render_submit()

      _ = render_async(view, 10_000)
      assert has_element?(view, "#test-tab-badge", "テストなし")
      assert has_element?(view, "#test-result-status-badge", "テストなし")
      assert has_element?(view, "#test-no-tests-guide")
    end

    test "構文エラーを含むコードで失敗詳細が表示され、エディタ DOM ID が不変であること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      broken_code = "broken(a, b\n"
      render_hook(view, "run_tests", %{"test_run" => %{"code" => broken_code}})

      rendered = render_async(view, 10_000)
      assert has_element?(view, "#test-result-status-badge", "失敗 (1件)")
      assert has_element?(view, "#test-failure-entry-1")
      assert extract_editor_ids(rendered) == initial_ids
    end

    test "無限ループテスト実行中に二重実行拒否と「テスト中断」で過去結果が残らず安全に中断・再実行できること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      # 一度テストに合格させてから、次のテスト実行・中断時に過去結果が残らないことを検証する
      render_hook(view, "run_tests", %{"test_run" => %{"code" => "test(ok, true, true)."}})
      assert render_async(view, 10_000) =~ "すべてのテストが合格しました。"
      assert has_element?(view, "#test-result-container")

      infinite_code = """
      test(infinite_loop, (repeat, fail), true).
      """

      render_hook(view, "run_tests", %{"test_run" => %{"code" => infinite_code}})

      refute has_element?(view, "#test-result-container")
      assert has_element?(view, "#test-tab-badge", "実行中...")
      assert has_element?(view, "#run-tests-button[disabled][aria-busy=\"true\"]", "テスト実行中...")
      assert has_element?(view, "#test-runner-panel[aria-busy=\"true\"]")
      assert has_element?(view, "#test-running-indicator[role=\"status\"]")
      assert has_element?(view, "#cancel-tests-button")

      # 実行中の二重送信は拒否され実行中状態を維持すること
      render_hook(view, "run_tests", %{"test_run" => %{"code" => "test(a, true, true)."}})

      assert has_element?(
               view,
               "#test-error-alert",
               "現在テストを実行中です。完了を待つか「テスト中断」を押してください。"
             )

      assert has_element?(view, "#run-tests-button[disabled]")

      # 「テスト中断」ボタンで即座に停止・復帰でき、前回の合格結果も残らないこと
      view |> element("#cancel-tests-button") |> render_click()

      refute has_element?(view, "#run-tests-button[disabled]")
      refute has_element?(view, "#cancel-tests-button")
      refute has_element?(view, "#test-result-container")
      assert has_element?(view, "#test-error-alert", "テストの実行を中断しました。")

      # 中断後に正常なテストを再実行できること
      render_hook(view, "run_tests", %{"test_run" => %{"code" => "test(ok2, true, true)."}})
      rendered_ok = render_async(view, 10_000)
      assert rendered_ok =~ "すべてのテストが合格しました。"
      assert has_element?(view, "#test-result-status-badge", "合格")
    end

    @tag :requires_mosa
    test "無限ループテスト実行中の「停止 / リセット」でテスト中断と Mosa セッション再起動が行われ再実行できること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      render_hook(view, "run_tests", %{"test_run" => %{"code" => "test(ok, true, true)."}})
      assert render_async(view, 10_000) =~ "すべてのテストが合格しました。"

      infinite_code = """
      test(infinite_loop, (repeat, fail), true).
      """

      render_hook(view, "run_tests", %{"test_run" => %{"code" => infinite_code}})
      assert has_element?(view, "#run-tests-button[disabled]")

      view |> element("#reset-session-button") |> render_click()

      refute has_element?(view, "#run-tests-button[disabled]")
      refute has_element?(view, "#cancel-tests-button")
      refute has_element?(view, "#test-tab-badge")
      refute has_element?(view, "#test-result-container")
      assert render(view) =~ "実行を中断し、Mosa セッションをリセットしました。"

      # リセット後に正常なテストを再実行できること
      render_hook(view, "run_tests", %{"test_run" => %{"code" => "test(ok3, true, true)."}})
      rendered_ok = render_async(view, 10_000)
      assert rendered_ok =~ "すべてのテストが合格しました。"
      assert has_element?(view, "#test-result-status-badge", "合格")
    end

    test "無限ループテスト実行中に LiveView が :normal 終了した場合、mosatest OS プロセスと一時作業ディレクトリが確実に終了・削除されること",
         %{conn: conn} do
      unique = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
      marker_file = Path.join(System.tmp_dir!(), "editor_live_normal_stop_#{unique}")
      work_dir_token = "mosa_live_marker_#{unique}.txt"

      on_exit(fn ->
        File.rm(marker_file)
      end)

      {:ok, view, _html} = live(conn, ~p"/editor")

      infinite_code = """
      test(infinite_loop, (
        open('#{work_dir_token}', write, S1), write(S1, ok), close(S1),
        open('#{marker_file}', write, S2), write(S2, started), close(S2),
        repeat, fail
      ), true).
      """

      render_hook(view, "run_tests", %{"test_run" => %{"code" => infinite_code}})
      assert has_element?(view, "#test-running-indicator[role=\"status\"]")

      # mosatest が実際に起動して一時作業ディレクトリ上で無限ループへ入ったことを確認する
      assert wait_until(fn -> File.regular?(marker_file) end)

      assert [marker_in_work_dir] =
               Path.wildcard(Path.join([System.tmp_dir!(), "mosa_ide_test_*", work_dir_token]))

      work_dir = Path.dirname(marker_in_work_dir)
      assert File.dir?(work_dir)

      mosatest_os_pid = find_os_pid_for_work_dir(work_dir)
      assert is_integer(mosatest_os_pid)
      assert os_process_alive?(mosatest_os_pid)

      GenServer.stop(view.pid, :normal)
      assert wait_until(fn -> not os_process_alive?(mosatest_os_pid) end)
      assert wait_until(fn -> not File.exists?(work_dir) end)
    end
  end

  describe "デバッガパネル UI と入力検証" do
    test "デバッガタブ・開始フォーム・空状態・アクセシビリティ属性・タブ切替・クリアが機能すること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      assert has_element?(view, "form#debug-start-form")

      assert has_element?(
               view,
               "input#debug-code[type=\"hidden\"][name=\"debug[code]\"][phx-update=\"ignore\"]"
             )

      assert has_element?(
               view,
               "input#debug-expression[type=\"hidden\"][name=\"debug[expression]\"]"
             )

      assert has_element?(
               view,
               "button#start-debug-button[type=\"submit\"][aria-busy=\"false\"]",
               "ステップデバッグ開始"
             )

      assert has_element?(
               view,
               "button#tab-debug[type=\"button\"][role=\"tab\"][tabindex=\"-1\"][aria-selected=\"false\"][aria-controls=\"debug-panel\"]",
               "デバッガ"
             )

      assert has_element?(
               view,
               "#debug-panel[phx-hook=\"MosaIdeWeb.EditorLive.DebugAutoScroll\"][role=\"tabpanel\"][tabindex=\"0\"][aria-labelledby=\"tab-debug\"][aria-busy=\"false\"][hidden]"
             )

      assert has_element?(view, "#debug-empty-state")
      refute has_element?(view, "#debug-tab-badge")
      refute has_element?(view, "button#clear-debug-button")

      # 初期マウント時点では DebugSession を不要起動していないこと
      assert :sys.get_state(view.pid).socket.assigns.debug_session_pid == nil

      # タブ切替でデバッガパネルが表示され、ヘッダーのクリアボタンが切り替わること
      view |> element("#tab-debug") |> render_click()

      assert has_element?(view, "button#tab-debug[tabindex=\"0\"][aria-selected=\"true\"]")
      refute has_element?(view, "#debug-panel[hidden]")
      assert has_element?(view, "#debug-status-badge", "待機中")
      assert has_element?(view, "button#clear-debug-button")
      refute has_element?(view, "button#clear-output-button")
      assert extract_editor_ids(render(view)) == initial_ids
    end

    test "start_debug / debug_step への不正入力・サイズ超過・不正コマンドに対してクラッシュせずエラー表示すること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      # 空クエリ
      render_hook(view, "start_debug", %{"debug" => %{"expression" => "   "}})
      assert has_element?(view, "button#tab-debug[aria-selected=\"true\"]")

      assert has_element?(
               view,
               "#debug-error-alert",
               "デバッグするクエリを入力してください（例: grandparent(alice, Who).）。"
             )

      assert has_element?(view, "#debug-tab-badge", "エラー")

      # 不正ペイロード
      for invalid_payload <- [%{}, %{"debug" => %{}}, %{"debug" => %{"expression" => 123}}] do
        render_hook(view, "start_debug", invalid_payload)

        assert has_element?(
                 view,
                 "#debug-error-alert",
                 "不正なデバッグ開始リクエストを受信しました。"
               )
      end

      # クエリ長・コードサイズ上限超過
      oversized_query = String.duplicate("a", 4_097)
      render_hook(view, "start_debug", %{"debug" => %{"expression" => oversized_query}})
      assert has_element?(view, "#debug-error-alert", "クエリが長すぎます（最大 4096 文字まで）。")

      oversized_code = String.duplicate("a", 262_145)

      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "X = 1.", "code" => oversized_code}
      })

      assert has_element?(
               view,
               "#debug-error-alert",
               "コードのデータサイズが大きすぎます（最大 256 KB まで）。"
             )

      # クリアボタンで初期状態へ戻せること
      view |> element("#clear-debug-button") |> render_click()
      refute has_element?(view, "#debug-error-alert")
      refute has_element?(view, "#debug-tab-badge")
      assert has_element?(view, "#debug-empty-state")

      # 待機中に step や未知コマンドを送ってもクラッシュせずガイドを表示すること
      render_hook(view, "debug_step", %{"command" => "unknown_cmd"})
      assert has_element?(view, "#debug-error-alert", "不正なデバッグコマンドを受信しました。")

      render_hook(view, "debug_step", %{})
      assert has_element?(view, "#debug-error-alert", "不正なデバッグコマンドを受信しました。")

      render_hook(view, "debug_step", %{"command" => "creep"})

      assert has_element?(
               view,
               "#debug-error-alert",
               "現在はデバッグ操作を実行できない状態です。まず「ステップデバッグ開始」を押してください。"
             )

      assert extract_editor_ids(render(view)) == initial_ids
    end

    test ":accept_solution の単独ピリオド出力の境界ケース（空出力・後続行付き）を安全に結合できること" do
      base_result = %{
        status: :completed,
        entries: [],
        current_entry: nil,
        output: "",
        output_lines: [],
        goal_stack: [],
        prompt: :trace
      }

      base_socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          debug_run_seq: 1,
          debug_total_steps: 0,
          debug_entries: [],
          debug_output_lines: [],
          debug_phase: :awaiting_choice,
          debug_busy?: true,
          debug_goal_stack: [],
          debug_error: nil
        }
      }

      # 既存出力が空のときに "." のみ受け取った場合は不要な単独 "." 行を残さない
      {:noreply, empty_after_dot} =
        MosaIdeWeb.EditorLive.handle_async(
          :run_debug,
          {:ok, {1, :accept_solution, {:ok, %{base_result | output_lines: ["."]}}}},
          base_socket
        )

      assert empty_after_dot.assigns.debug_output_lines == []

      # 既存出力が空で "." の後に警告行が続く場合は後続行のみ保持する
      {:noreply, empty_with_trailing} =
        MosaIdeWeb.EditorLive.handle_async(
          :run_debug,
          {:ok, {1, :accept_solution, {:ok, %{base_result | output_lines: [".", "% 警告メッセージ"]}}}},
          base_socket
        )

      assert empty_with_trailing.assigns.debug_output_lines == ["% 警告メッセージ"]

      # 既存出力があり "." の後に警告行が続く場合は直前行へ "." を結合しつつ後続行を保持する
      socket_with_solution = %{
        base_socket
        | assigns: %{base_socket.assigns | debug_output_lines: ["X = 1"]}
      }

      {:noreply, merged_with_trailing} =
        MosaIdeWeb.EditorLive.handle_async(
          :run_debug,
          {:ok, {1, :accept_solution, {:ok, %{base_result | output_lines: [".", "% 警告メッセージ"]}}}},
          socket_with_solution
        )

      assert merged_with_trailing.assigns.debug_output_lines == ["X = 1.", "% 警告メッセージ"]
    end
  end

  describe "デバッガ連携（MosaIde.DebugSession）" do
    @describetag :requires_mosa

    test "デバッグ開始時の読み込み警告をステップ後も保持し、次の正常な読み込みで消す", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor")

      code = """
      :- write('Warning: main.pl:2:3: load warning'), nl.
      p :- write('Warning: main.pl:1:1: query output'), nl.
      """

      render_hook(view, "start_debug", %{"debug" => %{"expression" => "p.", "code" => code}})
      render_async(view, 5_000)

      assert_push_event(view, "prolog:diagnostics", %{
        markers: [%{source: "debug", severity: "warning", line: 2, column: 3}]
      })

      render_hook(view, "debug_step", %{"command" => "nodebug"})
      render_async(view, 5_000)
      assert has_element?(view, "#debug-output-body", "query output")
      assert [%{source: :debug, line: 2}] = :sys.get_state(view.pid).socket.assigns.diagnostics

      render_hook(view, "start_debug", %{"debug" => %{"expression" => "p.", "code" => "p."}})
      render_async(view, 5_000)
      assert_push_event(view, "prolog:diagnostics", %{markers: []})
    end

    test "初期サンプルでステップ実行（Call / Exit・深さ遷移・完了まで）が UI に可視化されること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      view
      |> form("#debug-start-form")
      |> render_submit()

      _ = render_async(view, 5_000)

      assert has_element?(view, "button#tab-debug[aria-selected=\"true\"]")
      assert has_element?(view, "#debug-tab-badge", "一時停止")
      assert has_element?(view, "#debug-status-badge", "一時停止")
      assert has_element?(view, "#debug-current-query", "?- grandparent(alice, Who).")
      assert has_element?(view, "#debug-step-creep")
      assert has_element?(view, "#debug-trace-entry-1[data-current=\"true\"]", "呼出 (Call)")
      assert has_element?(view, "#debug-trace-entry-1", "(1)")
      assert has_element?(view, "#debug-trace-entry-1", "grandparent(alice,_G1)")

      # ステップを進めて深さ (2) や Exit を経て完了（Who = charlie.）まで辿る
      for expected_step <- 2..6 do
        view |> element("#debug-step-creep") |> render_click()
        _ = render_async(view, 5_000)
        assert has_element?(view, "#debug-trace-entry-#{expected_step}[data-current=\"true\"]")
      end

      assert has_element?(view, "#debug-trace-entry-2", "(2)")
      assert has_element?(view, "#debug-trace-entry-3", "成功 (Exit)")
      assert has_element?(view, "#debug-trace-entry-6", "grandparent(alice,charlie)")

      view |> element("#debug-step-creep") |> render_click()
      rendered_done = render_async(view, 5_000)

      assert rendered_done =~ "Who = charlie."
      assert has_element?(view, "#debug-tab-badge", "完了")
      assert has_element?(view, "#debug-status-badge", "完了")
      assert has_element?(view, "#debug-output-body", "Who = charlie.")
      refute has_element?(view, "#debug-step-creep")
      assert extract_editor_ids(rendered_done) == initial_ids
    end

    test "バックトラック（Fail / Redo）・ゴールスタック表示（重複なし）・続行（nodebug）・中断（abort）が動作すること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      code = """
      c(1).
      c(2).
      """

      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "c(X), X > 1.", "code" => code}
      })

      _ = render_async(view, 5_000)

      # Call c(_G1) -> Exit c(1) -> Call 1>1 -> Fail 1>1 -> Redo c(_G1)
      for _ <- 1..4 do
        view |> element("#debug-step-creep") |> render_click()
        _ = render_async(view, 5_000)
      end

      assert has_element?(view, "#debug-trace-entry-4", "失敗 (Fail)")
      assert has_element?(view, "#debug-trace-entry-5", "再試行 (Redo)")

      # スタック表示 (g) では #debug-goal-stack が表示され、トレース履歴が重複増加しないこと
      view |> element("#debug-step-goals") |> render_click()
      _ = render_async(view, 5_000)

      assert has_element?(view, "#debug-goal-stack", "c(_G1)")
      refute has_element?(view, "#debug-trace-entry-6")
      assert has_element?(view, "#debug-trace-entry-5[data-current=\"true\"]")

      # 続行 (n) で最後まで実行完了し、ゴールスタック表示がクリアされること
      view |> element("#debug-step-nodebug") |> render_click()
      _ = render_async(view, 5_000)

      assert has_element?(view, "#debug-status-badge", "完了")
      assert has_element?(view, "#debug-output-body", "X = 2.")
      refute has_element?(view, "#debug-goal-stack")

      # 中断 (a) で途中停止し :aborted になること
      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "c(X), X > 1.", "code" => code}
      })

      _ = render_async(view, 5_000)
      view |> element("#debug-step-abort") |> render_click()
      _ = render_async(view, 5_000)

      assert has_element?(view, "#debug-tab-badge", "中断")
      assert has_element?(view, "#debug-status-badge", "中断")
      refute has_element?(view, "#debug-step-abort")
    end

    test "複数解の選択点待機から「次の解 (;)」で Redo へ進み、「解を確定 (Enter)」で完了できること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      code = """
      c(1).
      c(2).
      c(3).
      """

      render_hook(view, "start_debug", %{"debug" => %{"expression" => "c(X).", "code" => code}})
      _ = render_async(view, 5_000)

      # Call c(_G1) -> Exit c(1) -> 選択点待機 (X = 1)
      view |> element("#debug-step-creep") |> render_click()
      _ = render_async(view, 5_000)
      view |> element("#debug-step-creep") |> render_click()
      _ = render_async(view, 5_000)

      assert has_element?(view, "#debug-tab-badge", "次解待機")
      assert has_element?(view, "#debug-status-badge", "次解待機")
      assert has_element?(view, "#debug-step-next-solution")
      assert has_element?(view, "#debug-step-accept-solution")
      assert has_element?(view, "#debug-output-body", "X = 1")

      # 「次の解」で Redo ポートへ進むこと
      view |> element("#debug-step-next-solution") |> render_click()
      _ = render_async(view, 5_000)

      assert has_element?(view, "#debug-status-badge", "一時停止")
      assert has_element?(view, "#debug-trace-entry-3", "再試行 (Redo)")

      # Exit c(2) を経て再び選択点待機へ入り、「解を確定」で完了すること
      view |> element("#debug-step-creep") |> render_click()
      _ = render_async(view, 5_000)
      view |> element("#debug-step-creep") |> render_click()
      _ = render_async(view, 5_000)

      assert has_element?(view, "#debug-status-badge", "次解待機")
      assert has_element?(view, "#debug-output-body", "X = 2")

      view |> element("#debug-step-accept-solution") |> render_click()
      _ = render_async(view, 5_000)

      assert has_element?(view, "#debug-tab-badge", "完了")
      assert has_element?(view, "#debug-status-badge", "完了")

      # 確定ピリオド "." が別行に分離せず直前の解 "X = 2" へ結合されること
      output_text =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#debug-output-body")
        |> LazyHTML.text()

      assert output_text == "X = 1\nX = 2."
    end

    test "構文エラー表示からの復帰、「停止 / リセット」による初期化、LiveView 終了時の完全清掃が動作すること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      # 構文エラーコードでエラー表示後、正しいコードで復帰できること
      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "p(X).", "code" => "broken(1\n"}
      })

      _ = render_async(view, 5_000)
      assert has_element?(view, "#debug-status-badge", "エラー")
      assert has_element?(view, "#debug-error-alert", "コードの読み込みエラー:")

      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "p(X).", "code" => "p(ok).\n"}
      })

      _ = render_async(view, 5_000)
      refute has_element?(view, "#debug-error-alert")
      assert has_element?(view, "#debug-status-badge", "一時停止")

      # 「停止 / リセット」でデバッガ側も初期化され、オンデマンド起動していた DebugSession と OS プロセス・作業ディレクトリが解放されること
      reset_debug_pid = :sys.get_state(view.pid).socket.assigns.debug_session_pid
      assert is_pid(reset_debug_pid)
      reset_debug_os_pid = DebugSession.os_pid(reset_debug_pid)
      reset_debug_work_dir = DebugSession.work_dir(reset_debug_pid)
      reset_debug_ref = Process.monitor(reset_debug_pid)

      view |> element("#reset-session-button") |> render_click()
      assert has_element?(view, "#debug-status-badge", "待機中")
      refute has_element?(view, "#debug-tab-badge")
      refute has_element?(view, "#debug-trace-list")
      assert has_element?(view, "#debug-empty-state")
      assert :sys.get_state(view.pid).socket.assigns.debug_session_pid == nil
      assert_receive {:DOWN, ^reset_debug_ref, :process, ^reset_debug_pid, :normal}, 2_000
      assert wait_until(fn -> not os_process_alive?(reset_debug_os_pid) end)
      assert wait_until(fn -> not File.exists?(reset_debug_work_dir) end)

      # 再度トレース開始すれば新しい DebugSession がオンデマンド起動し、LiveView 終了時に完全清掃されること
      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "p(X).", "code" => "p(ok).\n"}
      })

      _ = render_async(view, 5_000)
      debug_pid = :sys.get_state(view.pid).socket.assigns.debug_session_pid
      assert is_pid(debug_pid)
      assert debug_pid != reset_debug_pid
      debug_os_pid = DebugSession.os_pid(debug_pid)
      debug_work_dir = DebugSession.work_dir(debug_pid)
      assert is_integer(debug_os_pid)
      assert File.dir?(debug_work_dir)

      debug_ref = Process.monitor(debug_pid)
      GenServer.stop(view.pid, :normal)

      assert_receive {:DOWN, ^debug_ref, :process, ^debug_pid, :normal}, 2_000
      assert wait_until(fn -> not os_process_alive?(debug_os_pid) end)
      assert wait_until(fn -> not File.exists?(debug_work_dir) end)
    end

    test "一時停止・選択点待機中のクリア抑止と leap / skip / retry / fail / write ボタンが UI から機能すること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      code = """
      step_before(1).
      target(1).
      wrapper(X) :- step_before(X), target(X).
      c(1).
      c(2).
      """

      # 1. spy + leap (l) ボタンで target/1 まで跳躍し、write / retry / fail / skip を検証
      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "spy(target/1), wrapper(1).", "code" => code}
      })

      _ = render_async(view, 5_000)
      assert has_element?(view, "#debug-step-leap", "リープ (l)")
      assert has_element?(view, "#clear-debug-button[disabled]")

      # 一時停止中に直接 clear_debug を送っても現在停止行が消失しないこと
      render_hook(view, "clear_debug", %{})
      assert has_element?(view, "#debug-trace-entry-1[data-current=\"true\"]", "wrapper(1)")

      view |> element("#debug-step-leap") |> render_click()
      _ = render_async(view, 5_000)
      assert has_element?(view, "#debug-trace-entry-2[data-current=\"true\"]", "target(1)")

      # 展開 (w) ボタンで履歴重複せずに展開出力が表示されること
      view |> element("#debug-step-write") |> render_click()
      _ = render_async(view, 5_000)
      assert has_element?(view, "#debug-output-body", "target(1)")
      refute has_element?(view, "#debug-trace-entry-3")

      # スキップ (s) -> Exit -> リトライ (r) -> Call -> 強制失敗 (f) -> Fail
      view |> element("#debug-step-skip") |> render_click()
      _ = render_async(view, 5_000)
      assert has_element?(view, "#debug-trace-entry-3", "成功 (Exit)")

      view |> element("#debug-step-retry") |> render_click()
      _ = render_async(view, 5_000)
      assert has_element?(view, "#debug-trace-entry-4", "呼出 (Call)")

      view |> element("#debug-step-fail") |> render_click()
      _ = render_async(view, 5_000)
      assert has_element?(view, "#debug-trace-entry-5", "失敗 (Fail)")

      # 2. 選択点待機中もクリアボタンが無効で、解表示が維持されること
      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "c(X).", "code" => code}
      })

      _ = render_async(view, 5_000)
      view |> element("#debug-step-nodebug") |> render_click()
      _ = render_async(view, 5_000)

      assert has_element?(view, "#debug-status-badge", "次解待機")
      assert has_element?(view, "#clear-debug-button[disabled]")
      render_hook(view, "clear_debug", %{})
      assert has_element?(view, "#debug-output-body", "X = 1")

      # 完了後はクリアボタンが有効になり初期化できること
      view |> element("#debug-step-accept-solution") |> render_click()
      _ = render_async(view, 5_000)
      assert has_element?(view, "#debug-status-badge", "完了")
      refute has_element?(view, "#clear-debug-button[disabled]")

      view |> element("#clear-debug-button") |> render_click()
      assert has_element?(view, "#debug-empty-state")
    end

    test "DebugSession の異常終了時にフラッシュ消去とエラー表示が行われ、再デバッグ開始で復帰できること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      # リセットで成功フラッシュを出した状態からデバッグを開始し、DebugSession を強制終了する
      view |> element("#reset-session-button") |> render_click()
      assert render(view) =~ "Mosa セッションをリセットしました。"

      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "p(X).", "code" => "p(1).\n"}
      })

      _ = render_async(view, 5_000)
      debug_pid = :sys.get_state(view.pid).socket.assigns.debug_session_pid
      assert is_pid(debug_pid)

      # 成功フラッシュ表示中に稼働中の DebugSession を :kill し、矛盾するフラッシュが消去されることを確認
      :sys.replace_state(view.pid, fn state ->
        %{
          state
          | socket:
              Phoenix.LiveView.put_flash(
                state.socket,
                :info,
                "Mosa セッションをリセットしました。"
              )
        }
      end)

      render_hook(view, "switch_tab", %{"tab" => "debug"})
      assert render(view) =~ "Mosa セッションをリセットしました。"

      debug_ref = Process.monitor(debug_pid)

      capture_log(fn ->
        Process.exit(debug_pid, :kill)
        assert_receive {:DOWN, ^debug_ref, :process, ^debug_pid, :killed}, 2_000
        assert wait_until(fn -> has_element?(view, "#debug-error-alert") end)
      end)

      assert Process.alive?(view.pid)
      assert has_element?(view, "#debug-status-badge", "エラー")
      assert has_element?(view, "#debug-error-alert", "Mosa セッションが強制終了されました")
      refute render(view) =~ "Mosa セッションをリセットしました。"
      assert extract_editor_ids(render(view)) == initial_ids

      # そのまま再度デバッグ開始すれば新しい DebugSession がオンデマンド起動して復帰できること
      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "p(X).", "code" => "p(recovered).\n"}
      })

      _ = render_async(view, 5_000)
      refute has_element?(view, "#debug-error-alert")
      assert has_element?(view, "#debug-status-badge", "一時停止")
      assert extract_editor_ids(render(view)) == initial_ids
    end

    test "トレース履歴が 200 件を超過した場合は最新 200 件へトリミングされ注記が表示されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      code = """
      countdown(0) :- !.
      countdown(N) :- N > 0, M is N - 1, countdown(M).
      """

      render_hook(view, "start_debug", %{
        "debug" => %{
          "expression" => "leash([none, fail]), (countdown(55), 1 =:= 2).",
          "code" => code
        }
      })

      rendered = render_async(view, 5_000)

      items =
        rendered
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#debug-trace-list > li")

      assert Enum.count(items) == 200
      assert rendered =~ "最新 200 件を表示中"
      refute has_element?(view, "#debug-trace-entry-1")
      assert has_element?(view, "#debug-status-badge", "一時停止")
    end

    test "一時停止中の入力検証エラーで操作権が維持され、再開始中は前回ボタン群が残像表示されないこと", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      code = "p(1).\n"
      render_hook(view, "start_debug", %{"debug" => %{"expression" => "p(X).", "code" => code}})
      _ = render_async(view, 5_000)

      assert has_element?(view, "#debug-status-badge", "一時停止")
      assert has_element?(view, "#debug-step-creep")
      assert has_element?(view, "#clear-debug-button[disabled]")

      # 一時停止中に空クエリや文字数超過の start_debug を送っても停止フェーズとステップ操作が維持されること
      render_hook(view, "start_debug", %{"debug" => %{"expression" => "   "}})

      assert has_element?(
               view,
               "#debug-error-alert",
               "デバッグするクエリを入力してください（例: grandparent(alice, Who).）。"
             )

      assert has_element?(view, "#debug-status-badge", "一時停止")
      assert has_element?(view, "#debug-step-creep")
      assert has_element?(view, "#clear-debug-button[disabled]")

      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => String.duplicate("a", 4_097)}
      })

      assert has_element?(view, "#debug-error-alert", "クエリが長すぎます（最大 4096 文字まで）。")
      assert has_element?(view, "#debug-status-badge", "一時停止")
      assert has_element?(view, "#debug-step-creep")

      for expression <- ["p(X). true.", "p('abc", "% comment"] do
        render_hook(view, "start_debug", %{"debug" => %{"expression" => expression}})
        _ = render_async(view, 5_000)
        assert has_element?(view, "#debug-error-alert")
        assert has_element?(view, "#debug-trace-entry-1[data-current=\"true\"]")
        assert has_element?(view, "#debug-step-creep")
        assert has_element?(view, "#debug-step-abort")
      end

      # そのままステップ実行を継続でき、エラー表示が解消されること
      view |> element("#debug-step-creep") |> render_click()
      _ = render_async(view, 5_000)
      refute has_element?(view, "#debug-error-alert")
      assert has_element?(view, "#debug-trace-entry-2[data-current=\"true\"]", "成功 (Exit)")

      # 一時停止中から新しいトレースを再開始した直後（実行中）に、前回のステップボタン群が残らないこと
      render_hook(view, "start_debug", %{
        "debug" => %{"expression" => "notrace, repeat, fail.", "code" => code}
      })

      assert has_element?(view, "#debug-status-badge", "実行中...")
      assert has_element?(view, "#start-debug-button[disabled]")
      refute has_element?(view, "#debug-step-creep")
      refute has_element?(view, "#debug-step-next-solution")

      # 停止 / リセットで安全に中断・初期化できること
      view |> element("#reset-session-button") |> render_click()
      assert has_element?(view, "#debug-status-badge", "待機中")
      refute has_element?(view, "#start-debug-button[disabled]")
    end
  end

  describe "ビルドパネル UI と入力検証" do
    test "ビルドタブ・フォーム・入力支援無効化属性・初期空状態が表示されアクセシビリティ属性が正しいこと", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, ~p"/editor")

      assert has_element?(
               view,
               "button#tab-build[type=\"button\"][role=\"tab\"][tabindex=\"-1\"][aria-selected=\"false\"][aria-controls=\"build-panel\"]",
               "ビルド"
             )

      assert has_element?(
               view,
               "#build-panel[role=\"tabpanel\"][tabindex=\"0\"][aria-labelledby=\"tab-build\"][aria-busy=\"false\"][hidden]"
             )

      assert has_element?(view, "form#build-form")
      refute has_element?(view, "form#build-form[phx-change]")
      refute has_element?(view, "input#build-output-name[phx-change]")

      assert has_element?(
               view,
               "input#build-code[type=\"hidden\"][name=\"build[code]\"][phx-update=\"ignore\"]"
             )

      assert has_element?(
               view,
               "input#build-output-name[type=\"text\"][name=\"build[output_name]\"][value=\"main\"][maxlength=\"64\"][autocomplete=\"off\"][autocorrect=\"off\"][autocapitalize=\"none\"][spellcheck=\"false\"]"
             )

      assert has_element?(
               view,
               "input#build-option-interactive[type=\"checkbox\"][name=\"build[interactive]\"][value=\"true\"]"
             )

      assert has_element?(
               view,
               "input#build-option-debug[type=\"checkbox\"][name=\"build[debug]\"][value=\"true\"]"
             )

      assert has_element?(
               view,
               "input#build-option-verbose[type=\"checkbox\"][name=\"build[verbose]\"][value=\"true\"]"
             )

      assert has_element?(
               view,
               "button#run-build-button[type=\"submit\"][aria-busy=\"false\"]",
               "ビルド実行"
             )

      assert has_element?(view, "#build-empty-state")
      refute has_element?(view, "#build-tab-badge")
      refute has_element?(view, "button#clear-build-button")

      [initial_build_code] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("input#build-code")
        |> LazyHTML.attribute("value")

      assert initial_build_code =~ "grandparent(X, Z) :-"
    end

    test "ビルドタブの切り替えとクリアボタン切り替えが機能し、エディタ DOM ID が保持されること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      view |> element("#tab-build") |> render_click()

      assert has_element?(view, "button#tab-output[tabindex=\"-1\"][aria-selected=\"false\"]")
      assert has_element?(view, "button#tab-build[tabindex=\"0\"][aria-selected=\"true\"]")
      assert has_element?(view, "#output-tabpanel[hidden]")
      refute has_element?(view, "#build-panel[hidden]")
      refute has_element?(view, "button#clear-output-button")
      assert has_element?(view, "button#clear-build-button")
      assert extract_editor_ids(render(view)) == initial_ids

      view |> element("#tab-output") |> render_click()

      assert has_element?(view, "button#tab-output[tabindex=\"0\"][aria-selected=\"true\"]")
      assert has_element?(view, "#build-panel[hidden]")
      assert has_element?(view, "button#clear-output-button")
      refute has_element?(view, "button#clear-build-button")
      assert extract_editor_ids(render(view)) == initial_ids
    end

    test "run_build への不正ペイロード・不正出力名・コードサイズ超過時にクラッシュせずエラー表示すること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      for invalid_payload <- [
            %{},
            %{"build" => %{"code" => 123}},
            %{"build" => %{"output_name" => 123}},
            %{"build" => %{"interactive" => "invalid_bool"}}
          ] do
        render_hook(view, "run_build", invalid_payload)

        assert has_element?(
                 view,
                 "#build-error-alert",
                 "不正なビルド実行リクエストを受信しました。"
               )

        assert has_element?(view, "button#tab-build[aria-selected=\"true\"]")
        assert extract_editor_ids(render(view)) == initial_ids
      end

      for bad_output_name <- [
            "",
            "../evil",
            "main.pl",
            "MAIN.PL",
            "other.pl",
            "main.",
            "アプリ.",
            String.duplicate("a", 65),
            "app\0",
            <<0xFF, 0xFE>>
          ] do
        render_hook(view, "run_build", %{
          "build" => %{"output_name" => bad_output_name, "code" => "main."}
        })

        assert has_element?(view, "#build-error-alert", "出力ファイル名（-o）が不正です。")
        assert has_element?(view, "#build-tab-badge", "エラー")
        assert extract_editor_ids(render(view)) == initial_ids
      end

      # 65 文字・ヌルバイト・非 UTF-8 の不正出力名はフォームに保持しない一方、同時に変更した有効なチェックボックス値は保持すること
      render_hook(view, "run_build", %{
        "build" => %{
          "output_name" => String.duplicate("a", 65),
          "code" => "main.",
          "interactive" => "true",
          "debug" => "true",
          "verbose" => "true"
        }
      })

      assert has_element?(view, "#build-error-alert", "出力ファイル名（-o）が不正です。")
      build_form = :sys.get_state(view.pid).socket.assigns.build_form
      form_output_name = build_form[:output_name].value
      refute form_output_name == String.duplicate("a", 65)
      refute String.contains?(form_output_name, <<0>>)
      assert String.valid?(form_output_name)
      assert has_element?(view, "#build-option-interactive[checked]")
      assert has_element?(view, "#build-option-debug[checked]")
      assert has_element?(view, "#build-option-verbose[checked]")

      oversized_code = String.duplicate("a", 262_145)

      render_hook(view, "run_build", %{
        "build" => %{"output_name" => "valid_app", "code" => oversized_code}
      })

      assert has_element?(
               view,
               "#build-error-alert",
               "コードのデータサイズが大きすぎます（最大 256 KB まで）。"
             )

      stored_code = :sys.get_state(view.pid).socket.assigns.code
      assert byte_size(stored_code) < 262_144
      assert :sys.get_state(view.pid).socket.assigns.build_form[:output_name].value == "valid_app"

      view |> element("#clear-build-button") |> render_click()
      refute has_element?(view, "#build-error-alert")
      assert has_element?(view, "#build-empty-state")
      refute has_element?(view, "#build-tab-badge")
      assert extract_editor_ids(render(view)) == initial_ids
    end

    test "陳腐化した seq のビルド完了で孤児成果物が即座に削除され、非同期異常終了・キャンセル終了も安全に処理されること" do
      tmp_file =
        Path.join(
          System.tmp_dir!(),
          "editor_live_orphan_#{System.unique_integer([:positive, :monotonic])}.bin"
        )

      File.write!(tmp_file, "dummy-binary-payload")
      on_exit(fn -> File.rm(tmp_file) end)

      assert {:ok, artifact_info} =
               BuildArtifactStore.put(tmp_file, %{output_name: "stale_app"}, owner: self())

      assert {:ok, _} = BuildArtifactStore.fetch(artifact_info.token)

      base_socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          build_run_seq: 5,
          build_status: :running,
          build_result: nil,
          build_error: nil,
          pending_build_artifact_token: nil
        }
      }

      # 1. 陳腐化した seq (4 != 5) の完了では assigns を変えず孤児トークンをストアから即座に削除すること
      assert {:noreply, ^base_socket} =
               MosaIdeWeb.EditorLive.handle_async(
                 :run_build,
                 {:ok, {4, {:ok, %{artifact_result: artifact_info}}}},
                 base_socket
               )

      assert {:error, :not_found} = BuildArtifactStore.fetch(artifact_info.token)

      # 2. {:exit, {:shutdown, :cancel}} は状態を変化させず無視すること
      assert {:noreply, ^base_socket} =
               MosaIdeWeb.EditorLive.handle_async(
                 :run_build,
                 {:exit, {:shutdown, :cancel}},
                 base_socket
               )

      # 3. 実行中の非同期異常終了 {:exit, :boom} では警告ログを出しエラー状態へ遷移すること
      log =
        capture_log(fn ->
          {:noreply, errored_socket} =
            MosaIdeWeb.EditorLive.handle_async(:run_build, {:exit, :boom}, base_socket)

          assert errored_socket.assigns.build_status == :error
          assert errored_socket.assigns.build_result == nil
          assert errored_socket.assigns.build_error == "ビルドの実行中に予期しないエラーが発生しました。"
        end)

      assert log =~ "ビルド非同期タスクが異常終了"

      # 4. 非実行中（:idle）に届いた {:exit, :boom} は既存状態を上書きしないこと
      idle_socket = %{base_socket | assigns: %{base_socket.assigns | build_status: :idle}}

      assert {:noreply, ^idle_socket} =
               MosaIdeWeb.EditorLive.handle_async(:run_build, {:exit, :boom}, idle_socket)
    end

    test "ビルド成果物登録通知の遅延到着・異常終了時回収・正常完了後の保護が正しく動作すること" do
      tmp_file =
        Path.join(
          System.tmp_dir!(),
          "editor_live_pending_#{System.unique_integer([:positive, :monotonic])}.bin"
        )

      File.write!(tmp_file, "pending-binary-payload")
      on_exit(fn -> File.rm(tmp_file) end)

      assert {:ok, info1} =
               BuildArtifactStore.put(tmp_file, %{output_name: "app1"}, owner: self())

      assert {:ok, info2} =
               BuildArtifactStore.put(tmp_file, %{output_name: "app2"}, owner: self())

      assert {:ok, info3} =
               BuildArtifactStore.put(tmp_file, %{output_name: "app3"}, owner: self())

      running_socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          build_run_seq: 7,
          build_status: :running,
          build_result: nil,
          build_error: nil,
          pending_build_artifact_token: nil
        }
      }

      # 1. 実行中かつ seq 一致で登録トークンが保持され、非同期異常終了時にストアから即時回収されること
      assert {:noreply, tracked_socket} =
               MosaIdeWeb.EditorLive.handle_info(
                 {:build_artifact_registered, 7, info1.token},
                 running_socket
               )

      assert tracked_socket.assigns.pending_build_artifact_token == info1.token
      assert {:ok, _} = BuildArtifactStore.fetch(info1.token)

      capture_log(fn ->
        assert {:noreply, errored_socket} =
                 MosaIdeWeb.EditorLive.handle_async(:run_build, {:exit, :boom}, tracked_socket)

        assert errored_socket.assigns.pending_build_artifact_token == nil
      end)

      assert {:error, :not_found} = BuildArtifactStore.fetch(info1.token)

      # 2. キャンセル等で seq が進んだ後に遅延到着した登録通知は即座に削除されること
      cancelled_socket = %{
        running_socket
        | assigns: %{running_socket.assigns | build_run_seq: 8, build_status: :idle}
      }

      assert {:noreply, ^cancelled_socket} =
               MosaIdeWeb.EditorLive.handle_info(
                 {:build_artifact_registered, 7, info2.token},
                 cancelled_socket
               )

      assert {:error, :not_found} = BuildArtifactStore.fetch(info2.token)

      # 3. 正常完了が先に処理された後で同一 seq・同一トークンの通知が届いても有効成果物を誤削除しないこと
      succeeded_socket = %{
        running_socket
        | assigns: %{
            running_socket.assigns
            | build_status: :succeeded,
              build_result: %{status: :succeeded, artifact_token: info3.token}
          }
      }

      assert {:noreply, ^succeeded_socket} =
               MosaIdeWeb.EditorLive.handle_info(
                 {:build_artifact_registered, 7, info3.token},
                 succeeded_socket
               )

      assert {:ok, _} = BuildArtifactStore.fetch(info3.token)
      assert :ok == BuildArtifactStore.delete(info3.token)
    end
  end

  describe "ビルド連携（mosac）" do
    @describetag :requires_mosac

    test "日本語出力名でビルド成功・SHA-256表示・実行ファイルダウンロード・クリアが動作すること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      standalone_code = """
      :- initialization(main, main).

      main :-
          X is 7 * 7,
          write(X),
          nl.
      """

      render_hook(view, "run_build", %{
        "build" => %{
          "code" => standalone_code,
          "output_name" => "二乗アプリ",
          "interactive" => "false",
          "debug" => "false",
          "verbose" => "false"
        }
      })

      rendered = render_async(view, 30_000)
      assert rendered =~ "ビルドが完了しました（二乗アプリ）。"
      assert has_element?(view, "button#tab-build[aria-selected=\"true\"]")
      assert has_element?(view, "#build-tab-badge", "成功")
      assert has_element?(view, "#build-result-status-badge", "成功")
      assert has_element?(view, "#build-result-summary[role=\"status\"]")
      assert has_element?(view, "#build-artifact-card", "二乗アプリ")

      stored_result = :sys.get_state(view.pid).socket.assigns.build_result
      refute Map.has_key?(stored_result, :stderr)
      refute Map.has_key?(stored_result, :raw_output)
      refute Map.has_key?(stored_result, :path)
      refute Map.has_key?(stored_result, :artifact_result)
      refute Map.has_key?(stored_result, :artifact_expires_at_ms)

      assert has_element?(view, "#build-artifact-sha256", stored_result.artifact_sha256)

      assert has_element?(
               view,
               "a#download-artifact-link[download=\"二乗アプリ\"]",
               "実行ファイルをダウンロード"
             )

      [download_href] =
        rendered
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a#download-artifact-link")
        |> LazyHTML.attribute("href")

      dl_conn = get(build_conn(), download_href)
      assert dl_conn.status == 200
      assert byte_size(dl_conn.resp_body) == stored_result.artifact_size
      assert get_resp_header(dl_conn, "content-type") == ["application/octet-stream"]
      assert get_resp_header(dl_conn, "x-artifact-sha256") == [stored_result.artifact_sha256]

      encoded_name = URI.encode("二乗アプリ", &URI.char_unreserved?/1)
      assert [disposition] = get_resp_header(dl_conn, "content-disposition")
      assert String.starts_with?(disposition, "attachment;")
      assert String.contains?(disposition, "filename*=utf-8''#{encoded_name}")

      # クリアボタンで画面表示とストア上の成果物が両方削除されること
      view |> element("#clear-build-button") |> render_click()
      refute has_element?(view, "#build-result-container")
      assert has_element?(view, "#build-empty-state")
      assert {:error, :not_found} = BuildArtifactStore.fetch(stored_result.artifact_token)
      assert get(build_conn(), download_href).status == 404
    end

    test "--interactive・--debug・--verbose オプション付きでビルドでき詳細ログが表示されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      render_hook(view, "run_build", %{
        "build" => %{
          "code" => "greet(hello).\n",
          "output_name" => "interactive_cli",
          "interactive" => "true",
          "debug" => "true",
          "verbose" => "true"
        }
      })

      _rendered = render_async(view, 30_000)
      assert has_element?(view, "#build-result-status-badge", "成功")
      assert has_element?(view, "#build-artifact-card", "interactive_cli")
      assert has_element?(view, "#build-stderr-section")
      assert has_element?(view, "#build-stderr-body", "mosac:")
      assert has_element?(view, "#build-option-interactive[checked]")
      assert has_element?(view, "#build-option-debug[checked]")
      assert has_element?(view, "#build-option-verbose[checked]")

      view |> element("#clear-build-button") |> render_click()
    end

    test "構文エラーを含むコードのビルドでは失敗バッジと診断エラー一覧が表示されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      broken_code = """
      :- initialization(main, main).
      broken(a, b
      """

      render_hook(view, "run_build", %{
        "build" => %{
          "code" => broken_code,
          "output_name" => "broken_app"
        }
      })

      _rendered = render_async(view, 30_000)
      assert has_element?(view, "#build-tab-badge", "失敗")
      assert has_element?(view, "#build-result-status-badge", "失敗")
      assert has_element?(view, "#build-diagnostic-list")
      assert has_element?(view, "#build-diagnostic-entry-1")
      refute has_element?(view, "#build-artifact-card")
    end

    test "LiveView 終了時に所有していたビルド成果物がストアから自動削除されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      render_hook(view, "run_build", %{
        "build" => %{
          "code" => ":- initialization(main, main).\nmain :- nl.\n",
          "output_name" => "auto_cleanup_app"
        }
      })

      rendered = render_async(view, 30_000)
      assert has_element?(view, "#build-artifact-card")

      token = :sys.get_state(view.pid).socket.assigns.build_result.artifact_token

      [download_href] =
        rendered
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a#download-artifact-link")
        |> LazyHTML.attribute("href")

      assert {:ok, _} = BuildArtifactStore.fetch(token)

      GenServer.stop(view.pid)

      assert wait_until(fn ->
               BuildArtifactStore.fetch(token) == {:error, :not_found}
             end)

      assert get(build_conn(), download_href).status == 404
    end

    test "ビルド実行中にキャンセルボタン表示・二重送信拒否・cancel_build 中断と再ビルドができること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      # 一度ビルドを成功させてから、次回ビルド開始・中断時に旧結果や旧成果物が残らないことを検証する
      quick_code = ":- initialization(main, main).\nmain :- write(ok), nl.\n"

      render_hook(view, "run_build", %{
        "build" => %{"code" => quick_code, "output_name" => "before_cancel_app"}
      })

      assert render_async(view, 30_000) =~ "ビルドが完了しました（before_cancel_app）。"
      assert has_element?(view, "#build-result-container")
      first_token = :sys.get_state(view.pid).socket.assigns.build_result.artifact_token
      assert {:ok, _} = BuildArtifactStore.fetch(first_token)

      slow_code = heavy_build_code("cancel_test")

      render_hook(view, "run_build", %{
        "build" => %{"code" => slow_code, "output_name" => "slow_cancel_app"}
      })

      # ビルド開始直後に旧成果物が破棄され、実行中 UI とキャンセルボタンが表示されること
      assert {:error, :not_found} = BuildArtifactStore.fetch(first_token)
      refute has_element?(view, "#build-result-container")
      assert has_element?(view, "#build-tab-badge", "ビルド中...")
      assert has_element?(view, "#run-build-button[disabled][aria-busy=\"true\"]", "ビルド中...")
      assert has_element?(view, "#build-panel[aria-busy=\"true\"]")
      assert has_element?(view, "#build-running-indicator[role=\"status\"]")
      assert has_element?(view, "#cancel-build-button")

      # 実行中の二重送信は拒否され、実行中状態を維持すること
      render_hook(view, "run_build", %{
        "build" => %{"code" => quick_code, "output_name" => "duplicate_app"}
      })

      assert has_element?(
               view,
               "#build-error-alert",
               "現在ビルドを実行中です。完了を待つか「ビルド中断」を押してください。"
             )

      assert has_element?(view, "#run-build-button[disabled]")

      # 「ビルド中断」クリックで即座に停止・復帰でき、前回の成果物カードも残らないこと
      view |> element("#cancel-build-button") |> render_click()

      refute has_element?(view, "#run-build-button[disabled]")
      refute has_element?(view, "#cancel-build-button")
      refute has_element?(view, "#build-result-container")
      assert has_element?(view, "#build-error-alert", "ビルドの実行を中断しました。")

      # 中断後に正常なビルドを再実行できること
      render_hook(view, "run_build", %{
        "build" => %{"code" => quick_code, "output_name" => "after_cancel_app"}
      })

      assert render_async(view, 30_000) =~ "ビルドが完了しました（after_cancel_app）。"
      assert has_element?(view, "#build-result-status-badge", "成功")
      assert has_element?(view, "#build-artifact-card", "after_cancel_app")

      view |> element("#clear-build-button") |> render_click()
    end

    test "ビルド成功後の入力エラーでは既存成果物を保持し、正常再ビルド開始時に旧トークンが即時削除されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")
      quick_code = ":- initialization(main, main).\nmain :- write(1), nl.\n"

      render_hook(view, "run_build", %{
        "build" => %{"code" => quick_code, "output_name" => "first_build_app"}
      })

      rendered1 = render_async(view, 30_000)
      assert has_element?(view, "#build-artifact-card", "first_build_app")
      token1 = :sys.get_state(view.pid).socket.assigns.build_result.artifact_token

      [download_href1] =
        rendered1
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a#download-artifact-link")
        |> LazyHTML.attribute("href")

      assert {:ok, _} = BuildArtifactStore.fetch(token1)

      # 送信前バリデーションエラー（出力名タイプミスやサイズ超過）では既存の成功済み成果物を破棄しないこと
      render_hook(view, "run_build", %{
        "build" => %{"code" => quick_code, "output_name" => "bad.pl"}
      })

      assert has_element?(view, "#build-error-alert", "出力ファイル名（-o）が不正です。")
      assert has_element?(view, "#build-tab-badge.badge-error", "エラー")
      assert has_element?(view, "#build-result-status-badge", "成功")
      assert has_element?(view, "#build-artifact-card", "first_build_app")
      assert {:ok, _} = BuildArtifactStore.fetch(token1)
      assert get(build_conn(), download_href1).status == 200

      # 正常な再ビルドを開始した直後に旧トークンがストアから即時削除されること
      render_hook(view, "run_build", %{
        "build" => %{"code" => quick_code, "output_name" => "second_build_app"}
      })

      assert {:error, :not_found} = BuildArtifactStore.fetch(token1)
      assert get(build_conn(), download_href1).status == 404

      rendered2 = render_async(view, 30_000)
      assert has_element?(view, "#build-artifact-card", "second_build_app")
      token2 = :sys.get_state(view.pid).socket.assigns.build_result.artifact_token
      assert token2 != token1

      [download_href2] =
        rendered2
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a#download-artifact-link")
        |> LazyHTML.attribute("href")

      assert get(build_conn(), download_href2).status == 200
      view |> element("#clear-build-button") |> render_click()
    end

    @tag :requires_mosa
    test "ビルド成功後の「停止 / リセット」では完了済みビルド結果と成果物が保持されダウンロード可能なこと", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")
      quick_code = ":- initialization(main, main).\nmain :- write(keep), nl.\n"

      render_hook(view, "run_build", %{
        "build" => %{"code" => quick_code, "output_name" => "preserved_app"}
      })

      rendered = render_async(view, 30_000)
      assert has_element?(view, "#build-artifact-card", "preserved_app")
      token = :sys.get_state(view.pid).socket.assigns.build_result.artifact_token

      [download_href] =
        rendered
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a#download-artifact-link")
        |> LazyHTML.attribute("href")

      # ビルド成功後に送信前バリデーションエラーを重ねた状態でリセットしても、
      # 残留エラーのみクリアされて完了済みビルド結果・成功バッジ・成果物が保持されること
      render_hook(view, "run_build", %{
        "build" => %{"code" => quick_code, "output_name" => "main."}
      })

      assert has_element?(view, "#build-error-alert", "出力ファイル名（-o）が不正です。")
      assert has_element?(view, "#build-tab-badge.badge-error", "エラー")

      # 完了後のセッションリセットでも成果物と表示を維持し、残留バリデーションエラーはクリアすること
      view |> element("#reset-session-button") |> render_click()

      assert render(view) =~ "Mosa セッションをリセットしました。"
      refute has_element?(view, "#build-error-alert")
      refute has_element?(view, "#build-tab-badge.badge-error")
      assert has_element?(view, "#build-tab-badge", "成功")
      assert has_element?(view, "#build-result-container")
      assert has_element?(view, "#build-artifact-card", "preserved_app")
      assert {:ok, _} = BuildArtifactStore.fetch(token)
      assert get(build_conn(), download_href).status == 200

      view |> element("#clear-build-button") |> render_click()
      assert {:error, :not_found} = BuildArtifactStore.fetch(token)
    end

    @tag :requires_mosa
    test "ビルド実行中の「停止 / リセット」でビルド中断と Mosa セッション再起動が行われ再ビルドできること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      render_hook(view, "run_build", %{
        "build" => %{"code" => heavy_build_code("reset_running"), "output_name" => "reset_app"}
      })

      assert has_element?(view, "#run-build-button[disabled]")
      assert has_element?(view, "#cancel-build-button")

      view |> element("#reset-session-button") |> render_click()

      refute has_element?(view, "#run-build-button[disabled]")
      refute has_element?(view, "#cancel-build-button")
      refute has_element?(view, "#build-tab-badge")
      refute has_element?(view, "#build-result-container")
      assert render(view) =~ "実行を中断し、Mosa セッションをリセットしました。"

      # リセット後に正常なビルドを再実行できること
      render_hook(view, "run_build", %{
        "build" => %{
          "code" => ":- initialization(main, main).\nmain :- nl.\n",
          "output_name" => "after_reset_app"
        }
      })

      assert render_async(view, 30_000) =~ "ビルドが完了しました（after_reset_app）。"
      assert has_element?(view, "#build-result-status-badge", "成功")

      view |> element("#clear-build-button") |> render_click()
    end

    test "ビルド実行中に LiveView が :normal 終了した場合、mosac 子孫プロセスと一時作業ディレクトリが確実に停止・削除されること",
         %{conn: conn} do
      unique = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
      marker = "mosa_live_build_marker_#{unique}"
      slow_code = heavy_build_code(marker)

      {:ok, view, _html} = live(conn, ~p"/editor")

      render_hook(view, "run_build", %{
        "build" => %{"code" => slow_code, "output_name" => "normal_stop_app"}
      })

      assert has_element?(view, "#build-running-indicator[role=\"status\"]")

      # 一意マーカー入りの main.pl が一時作業ディレクトリへ書き出され、mosac が起動したことを確認する
      assert wait_until(fn -> is_binary(find_build_work_dir_by_marker(marker)) end)
      work_dir = find_build_work_dir_by_marker(marker)
      assert is_binary(work_dir) and File.dir?(work_dir)

      assert wait_until(fn -> is_integer(find_os_pid_for_work_dir(work_dir)) end)
      mosac_os_pid = find_os_pid_for_work_dir(work_dir)
      assert is_integer(mosac_os_pid)
      assert os_process_alive?(mosac_os_pid)

      tracked_pids = [mosac_os_pid | find_descendant_os_pids(mosac_os_pid)] |> Enum.uniq()

      GenServer.stop(view.pid, :normal)

      assert wait_until(fn ->
               Enum.all?(tracked_pids, &(not os_process_alive?(&1)))
             end)

      assert wait_until(fn -> not File.exists?(work_dir) end)
    end
  end

  describe "入力補完（mosa-prolog 辞書連携）" do
    test "補完用 data-* 属性と Monaco 補完オプションが設定され、辞書 URL から有効な JSON を取得できること",
         %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/editor")

      assert has_element?(
               view,
               "#prolog-editor-container[phx-hook=\"MosaIdeWeb.EditorLive.PrologEditorPersistence\"][data-storage-key=\"mosa_ide:editor:main.pl\"][data-completions-url=\"/editor/completions\"][data-editor-language=\"mosa-prolog\"]"
             )

      doc = LazyHTML.from_fragment(html)
      container = LazyHTML.query(doc, "#prolog-editor-container")
      editor = LazyHTML.query(doc, "[data-testid=\"prolog-code-editor\"]")
      query_input = LazyHTML.query(doc, "input#prolog-query")

      assert [completions_url] = LazyHTML.attribute(container, "data-completions-url")
      assert completions_url == ~p"/editor/completions"
      assert LazyHTML.attribute(container, "data-editor-language") == ["mosa-prolog"]

      assert LazyHTML.attribute(editor, "data-change-event") == [""]
      [opts_json] = LazyHTML.attribute(editor, "data-opts")
      opts = Jason.decode!(opts_json)

      assert opts["language"] == "plaintext"

      assert opts["quickSuggestions"] == %{
               "other" => true,
               "comments" => false,
               "strings" => false
             }

      assert opts["suggestOnTriggerCharacters"] == true
      assert opts["wordBasedSuggestions"] == "off"
      assert opts["tabCompletion"] == "on"
      assert opts["snippetSuggestions"] == "inline"

      # 既存クエリ入力欄の補完無効化属性に干渉していないこと
      assert LazyHTML.attribute(query_input, "autocomplete") == ["off"]
      assert LazyHTML.attribute(query_input, "autocorrect") == ["off"]
      assert LazyHTML.attribute(query_input, "autocapitalize") == ["none"]
      assert LazyHTML.attribute(query_input, "spellcheck") == ["false"]

      # DOM 上の data-completions-url から実行環境に依存せず辞書 JSON を正常取得できること
      cache_id = make_ref()
      on_exit(fn -> MosaIde.CompletionLoader.clear_cache(cache_id) end)

      json_conn =
        build_conn()
        |> Plug.Conn.put_private(:completion_loader_opts,
          mosa_bin: :none,
          mosa_lib: :none,
          cache_id: cache_id
        )
        |> get(completions_url)

      assert json_conn.status == 200
      assert get_resp_header(json_conn, "content-type") == ["application/json; charset=utf-8"]
      assert get_resp_header(json_conn, "x-content-type-options") == ["nosniff"]

      payload = Jason.decode!(json_conn.resp_body)
      assert is_binary(payload["version"])
      assert payload["source"] == "static"
      assert is_list(payload["items"])
      assert length(payload["items"]) == length(MosaIde.CompletionCatalog.static_entries())
    end
  end

  describe "EditorComponents の状態別描画と不変条件" do
    test "ide_header/1 が各セッション状態に応じたラベルとバッジクラスを描画すること" do
      for {status, expected_label, expected_class} <- [
            {:idle, "待機中", "badge-ghost"},
            {:running, "実行中...", "badge-info"},
            {:error, "エラー", "badge-error"}
          ] do
        html = render_component(&EditorComponents.ide_header/1, status: status)
        doc = LazyHTML.from_fragment(html)
        badge = LazyHTML.query(doc, "#session-status-badge")

        assert LazyHTML.text(badge) =~ expected_label
        assert hd(LazyHTML.attribute(badge, "class")) =~ expected_class
      end
    end

    test "diagnostics_bar/1 が空時に非表示となり、エラー含有時と警告のみ時で配色を切り替え 5 件超を省略表示すること" do
      assert render_component(&EditorComponents.diagnostics_bar/1, diagnostics: [])
             |> String.trim() ==
               ""

      warning_only_html =
        render_component(&EditorComponents.diagnostics_bar/1,
          diagnostics: [
            %{source: :consult, severity: :warning, line: 4, column: nil, message: "未使用変数 X"}
          ]
        )

      warning_doc = LazyHTML.from_fragment(warning_only_html)
      warning_bar = LazyHTML.query(warning_doc, "#editor-diagnostics-bar")
      assert hd(LazyHTML.attribute(warning_bar, "class")) =~ "bg-warning/10"
      assert LazyHTML.text(LazyHTML.query(warning_doc, "#reveal-diagnostic-1")) =~ "4行目へ移動"

      many_diags =
        for idx <- 1..6 do
          %{
            source: :build,
            severity: if(idx == 1, do: :error, else: :warning),
            line: idx,
            column: 2,
            message: "diag #{idx}"
          }
        end

      error_html = render_component(&EditorComponents.diagnostics_bar/1, diagnostics: many_diags)
      error_doc = LazyHTML.from_fragment(error_html)
      error_bar = LazyHTML.query(error_doc, "#editor-diagnostics-bar")
      assert hd(LazyHTML.attribute(error_bar, "class")) =~ "bg-error/10"
      assert error_html =~ "診断メッセージ（6件）"
      assert error_html =~ "先頭 5 件を表示中"
      assert Enum.count(LazyHTML.query(error_doc, "#reveal-diagnostic-5")) == 1
      assert Enum.count(LazyHTML.query(error_doc, "#reveal-diagnostic-6")) == 0
    end

    test "results_tab_bar/1 がタブ選択状態・各タブバッジ・クリアボタン無効化・フック契約を維持すること" do
      test_form = Phoenix.Component.to_form(%{}, as: :test_run)

      html =
        render_component(&EditorComponents.results_tab_bar/1,
          active_tab: :build,
          test_form: test_form,
          initial_code: "parent(a, b).",
          test_status: :failed,
          test_result: %{failure_count: 2},
          debug_phase: :paused,
          debug_busy?: false,
          build_status: :succeeded,
          build_result: %{status: :succeeded},
          build_error: "送信前エラー",
          tablist_hook: "MosaIdeWeb.EditorLive.ResultsTabList"
        )

      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.attribute(LazyHTML.query(doc, "#results-tablist"), "phx-hook") == [
               "MosaIdeWeb.EditorLive.ResultsTabList"
             ]

      assert LazyHTML.attribute(LazyHTML.query(doc, "#tab-build"), "aria-selected") == ["true"]
      assert LazyHTML.attribute(LazyHTML.query(doc, "#tab-build"), "tabindex") == ["0"]
      assert LazyHTML.attribute(LazyHTML.query(doc, "#tab-output"), "aria-selected") == ["false"]
      assert LazyHTML.attribute(LazyHTML.query(doc, "#tab-output"), "tabindex") == ["-1"]

      assert LazyHTML.text(LazyHTML.query(doc, "#test-tab-badge")) =~ "失敗 (2件)"
      assert LazyHTML.text(LazyHTML.query(doc, "#debug-tab-badge")) =~ "一時停止"

      # ビルド成功済みでも build_error がある場合はエラーバッジを優先表示すること
      build_badge = LazyHTML.query(doc, "#build-tab-badge")
      assert LazyHTML.text(build_badge) =~ "エラー"
      assert hd(LazyHTML.attribute(build_badge, "class")) =~ "badge-error"

      assert Enum.count(LazyHTML.query(doc, "#clear-build-button")) == 1
      assert Enum.count(LazyHTML.query(doc, "#clear-output-button")) == 0
      assert Enum.count(LazyHTML.query(doc, "#clear-test-results-button")) == 0
      assert Enum.count(LazyHTML.query(doc, "#clear-debug-button")) == 0

      # デバッグ一時停止中はクリアボタンが無効化されること
      debug_html =
        render_component(&EditorComponents.results_tab_bar/1,
          active_tab: :debug,
          test_form: test_form,
          initial_code: "",
          test_status: :running,
          test_result: nil,
          debug_phase: :awaiting_choice,
          debug_busy?: false,
          build_status: :idle,
          build_result: nil,
          build_error: nil,
          tablist_hook: "MosaIdeWeb.EditorLive.ResultsTabList"
        )

      debug_doc = LazyHTML.from_fragment(debug_html)
      assert Enum.count(LazyHTML.query(debug_doc, "#cancel-tests-button")) == 1

      assert LazyHTML.attribute(LazyHTML.query(debug_doc, "#clear-debug-button"), "disabled") == [
               ""
             ]
    end

    test "test_panel/1 が idle / running / failed / no_tests / error の各状態を正しく描画すること" do
      failed_html =
        render_component(&EditorComponents.test_panel/1,
          active_tab: :tests,
          test_status: :failed,
          test_result: %{
            status: :failed,
            summary: "1 passed, 1 failed",
            duration_ms: 42,
            failure_count: 1,
            failures: [%{index: 1, file: "main.pl", detail: "expected true, got fail"}],
            stdout: "hello from stdout",
            unmatched_stderr: "warning line"
          },
          test_error: nil
        )

      failed_doc = LazyHTML.from_fragment(failed_html)
      assert LazyHTML.attribute(LazyHTML.query(failed_doc, "#test-runner-panel"), "hidden") == []
      assert LazyHTML.text(LazyHTML.query(failed_doc, "#test-result-status-badge")) =~ "失敗 (1件)"

      assert LazyHTML.text(LazyHTML.query(failed_doc, "#test-failure-entry-1")) =~
               "expected true, got fail"

      assert LazyHTML.text(LazyHTML.query(failed_doc, "#test-stdout-body")) =~ "hello from stdout"
      assert LazyHTML.text(LazyHTML.query(failed_doc, "#test-stderr-body")) =~ "warning line"

      no_tests_html =
        render_component(&EditorComponents.test_panel/1,
          active_tab: :tests,
          test_status: :no_tests,
          test_result: %{
            status: :no_tests,
            summary: "テストが見つかりません",
            duration_ms: 5,
            failure_count: 0,
            failures: [],
            stdout: "",
            unmatched_stderr: ""
          },
          test_error: nil
        )

      no_tests_doc = LazyHTML.from_fragment(no_tests_html)
      assert Enum.count(LazyHTML.query(no_tests_doc, "#test-no-tests-guide")) == 1
      assert LazyHTML.text(LazyHTML.query(no_tests_doc, "#test-result-status-badge")) =~ "テストなし"

      running_html =
        render_component(&EditorComponents.test_panel/1,
          active_tab: :tests,
          test_status: :running,
          test_result: nil,
          test_error: "前回の警告"
        )

      running_doc = LazyHTML.from_fragment(running_html)

      assert LazyHTML.attribute(LazyHTML.query(running_doc, "#test-runner-panel"), "aria-busy") ==
               ["true"]

      assert Enum.count(LazyHTML.query(running_doc, "#test-running-indicator")) == 1
      assert LazyHTML.text(LazyHTML.query(running_doc, "#test-error-alert")) =~ "前回の警告"
    end

    test "debugger_panel/1 が一時停止・選択点待機・トレース上限超過・ゴールスタックを正しく描画すること" do
      paused_html =
        render_component(&EditorComponents.debugger_panel/1,
          active_tab: :debug,
          debug_phase: :paused,
          debug_busy?: false,
          debug_query: "grandparent(alice, Who).",
          debug_entries: [
            %{step: 200, port: :call, depth: 1, goal: "grandparent(alice, _0)", leashed?: true},
            %{step: 201, port: :exit, depth: 2, goal: "parent(alice, bob)", leashed?: true}
          ],
          debug_total_steps: 201,
          debug_goal_stack: [%{depth: 1, goal: "grandparent(alice, _0)"}],
          debug_output_lines: ["Who = charlie."],
          debug_error: nil,
          max_trace_entries: 200,
          panel_hook: "MosaIdeWeb.EditorLive.DebugAutoScroll"
        )

      paused_doc = LazyHTML.from_fragment(paused_html)

      assert LazyHTML.attribute(LazyHTML.query(paused_doc, "#debug-panel"), "phx-hook") == [
               "MosaIdeWeb.EditorLive.DebugAutoScroll"
             ]

      assert Enum.count(LazyHTML.query(paused_doc, "#debug-step-creep")) == 1
      assert Enum.count(LazyHTML.query(paused_doc, "#debug-step-leap")) == 1
      assert Enum.count(LazyHTML.query(paused_doc, "#debug-step-next-solution")) == 0
      assert Enum.count(LazyHTML.query(paused_doc, "#debug-goal-stack")) == 1

      assert LazyHTML.attribute(
               LazyHTML.query(paused_doc, "#debug-trace-entry-201"),
               "data-current"
             ) == ["true"]

      assert LazyHTML.attribute(
               LazyHTML.query(paused_doc, "#debug-trace-entry-200"),
               "data-current"
             ) == ["false"]

      assert paused_html =~ "最新 200 件を表示中"
      assert LazyHTML.text(LazyHTML.query(paused_doc, "#debug-output-body")) =~ "Who = charlie."

      choice_html =
        render_component(&EditorComponents.debugger_panel/1,
          active_tab: :debug,
          debug_phase: :awaiting_choice,
          debug_busy?: false,
          debug_query: "parent(X, Y).",
          debug_entries: [],
          debug_total_steps: 0,
          debug_goal_stack: [],
          debug_output_lines: [],
          debug_error: nil,
          max_trace_entries: 200,
          panel_hook: "MosaIdeWeb.EditorLive.DebugAutoScroll"
        )

      choice_doc = LazyHTML.from_fragment(choice_html)
      assert LazyHTML.text(LazyHTML.query(choice_doc, "#debug-status-badge")) =~ "次解待機"
      assert Enum.count(LazyHTML.query(choice_doc, "#debug-step-next-solution")) == 1
      assert Enum.count(LazyHTML.query(choice_doc, "#debug-step-accept-solution")) == 1
      assert Enum.count(LazyHTML.query(choice_doc, "#debug-step-creep")) == 0
    end

    test "build_panel/1 が succeeded / failed / running の各状態と format_byte_size/1 を正しく描画すること" do
      build_form =
        Phoenix.Component.to_form(
          %{
            "output_name" => "二乗アプリ",
            "interactive" => "true",
            "debug" => "false",
            "verbose" => "true"
          },
          as: :build
        )

      succeeded_html =
        render_component(&EditorComponents.build_panel/1,
          active_tab: :build,
          build_form: build_form,
          initial_code: "main :- nl.",
          build_status: :succeeded,
          build_result: %{
            status: :succeeded,
            summary: "ビルドに成功しました",
            duration_ms: 1234,
            output_name: "二乗アプリ",
            artifact_token: "tok_abc123",
            artifact_size: 2048,
            artifact_sha256: String.duplicate("a", 64),
            diagnostics: [],
            diagnostic_count: 0,
            stdout: "built ok",
            unmatched_stderr: "linker info"
          },
          build_error: nil
        )

      succeeded_doc = LazyHTML.from_fragment(succeeded_html)
      assert LazyHTML.attribute(LazyHTML.query(succeeded_doc, "#build-panel"), "hidden") == []

      assert LazyHTML.attribute(
               LazyHTML.query(succeeded_doc, "#build-option-interactive"),
               "checked"
             ) == [""]

      assert LazyHTML.attribute(LazyHTML.query(succeeded_doc, "#build-option-debug"), "checked") ==
               []

      assert LazyHTML.attribute(LazyHTML.query(succeeded_doc, "#build-option-verbose"), "checked") ==
               [""]

      assert LazyHTML.text(LazyHTML.query(succeeded_doc, "#build-artifact-card")) =~ "2.0 KB"

      assert LazyHTML.attribute(LazyHTML.query(succeeded_doc, "#download-artifact-link"), "href") ==
               [
                 "/builds/tok_abc123/download"
               ]

      assert hd(
               LazyHTML.attribute(LazyHTML.query(succeeded_doc, "#build-stderr-section"), "class")
             ) =~
               "border-base-300"

      failed_html =
        render_component(&EditorComponents.build_panel/1,
          active_tab: :build,
          build_form: build_form,
          initial_code: "bad(",
          build_status: :failed,
          build_result: %{
            status: :failed,
            summary: "コンパイルエラー",
            duration_ms: 88,
            output_name: "main",
            artifact_token: nil,
            artifact_size: nil,
            artifact_sha256: nil,
            diagnostics: [%{index: 1, file: "main.pl", detail: "syntax error at line 1"}],
            diagnostic_count: 1,
            stdout: "",
            unmatched_stderr: "compile failed"
          },
          build_error: nil
        )

      failed_doc = LazyHTML.from_fragment(failed_html)
      assert LazyHTML.text(LazyHTML.query(failed_doc, "#build-result-status-badge")) =~ "失敗 (1件)"
      assert Enum.count(LazyHTML.query(failed_doc, "#build-artifact-card")) == 0

      assert LazyHTML.text(LazyHTML.query(failed_doc, "#build-diagnostic-entry-1")) =~
               "syntax error at line 1"

      assert hd(LazyHTML.attribute(LazyHTML.query(failed_doc, "#build-stderr-section"), "class")) =~
               "text-error"

      running_html =
        render_component(&EditorComponents.build_panel/1,
          active_tab: :build,
          build_form: build_form,
          initial_code: "",
          build_status: :running,
          build_result: nil,
          build_error: nil
        )

      running_doc = LazyHTML.from_fragment(running_html)

      assert LazyHTML.attribute(LazyHTML.query(running_doc, "#run-build-button"), "disabled") == [
               ""
             ]

      assert Enum.count(LazyHTML.query(running_doc, "#cancel-build-button")) == 1
      assert Enum.count(LazyHTML.query(running_doc, "#build-running-indicator")) == 1

      assert EditorComponents.format_byte_size(0) == "0 B"
      assert EditorComponents.format_byte_size(1023) == "1023 B"
      assert EditorComponents.format_byte_size(1024) == "1.0 KB"
      assert EditorComponents.format_byte_size(1_048_576) == "1.00 MB"
    end
  end

  describe "診断マーカー連携（prolog:diagnostics / prolog:reveal_line）" do
    test "reset_session で空マーカーを push_event し、reveal_diagnostic_line が行・列を安全検証して送信すること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      refute has_element?(view, "#editor-diagnostics-bar")

      # reset_session で必ずマーカークリアイベントが送信されること
      view
      |> element("#reset-session-button")
      |> render_click()

      assert_push_event(view, "prolog:diagnostics", %{markers: []})

      # 正常な行・列指定では prolog:reveal_line が発火すること
      render_click(view, "reveal_diagnostic_line", %{"line" => "5", "column" => "12"})
      assert_push_event(view, "prolog:reveal_line", %{line: 5, column: 12})

      # 列未指定時は column: 1 へ補完されること
      render_click(view, "reveal_diagnostic_line", %{"line" => "3"})
      assert_push_event(view, "prolog:reveal_line", %{line: 3, column: 1})

      # 不正値ではクラッシュせずイベントも送信されないこと
      render_click(view, "reveal_diagnostic_line", %{"line" => "0", "column" => "1"})
      render_click(view, "reveal_diagnostic_line", %{"line" => "abc"})
      refute_push_event(view, "prolog:reveal_line", %{})
    end

    test "外部バイナリ非依存で全4タブのクリア・実行中断・非同期エラー時に古い診断状態が確実に消去されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      inject_diag = fn tab_str, attrs ->
        :sys.replace_state(view.pid, fn state ->
          updated_socket =
            Enum.reduce(attrs, state.socket, fn {key, val}, acc ->
              Phoenix.Component.assign(acc, key, val)
            end)

          %{state | socket: updated_socket}
        end)

        render_click(view, "switch_tab", %{"tab" => tab_str})
      end

      # 1. デバッガタブの clear_debug で :debug 診断が消去されること
      assert inject_diag.("debug", %{
               debug_phase: :error,
               debug_busy?: false,
               debug_error: "読み込み失敗",
               diagnostics: [
                 %{
                   source: :debug,
                   severity: :error,
                   line: 2,
                   column: 5,
                   end_column: nil,
                   message: "err"
                 }
               ]
             }) =~ "2:5へ移動"

      assert has_element?(view, "#editor-diagnostics-bar")

      view |> element("#clear-debug-button") |> render_click()
      assert_push_event(view, "prolog:diagnostics", %{markers: []})
      refute has_element?(view, "#editor-diagnostics-bar")

      # 2. テスト実行中の cancel_tests で前回の :test 診断が消去されること
      assert inject_diag.("tests", %{
               test_status: :running,
               diagnostics: [
                 %{
                   source: :test,
                   severity: :error,
                   line: 3,
                   column: 1,
                   end_column: nil,
                   message: "test err"
                 }
               ]
             }) =~ "3:1へ移動"

      view |> element("#cancel-tests-button") |> render_click()
      assert_push_event(view, "prolog:diagnostics", %{markers: []})
      refute has_element?(view, "#editor-diagnostics-bar")

      # 3. テスト結果の clear_test_results で :test 診断が消去されること
      assert inject_diag.("tests", %{
               test_status: :failed,
               diagnostics: [
                 %{
                   source: :test,
                   severity: :warning,
                   line: 4,
                   column: nil,
                   end_column: nil,
                   message: "warn"
                 }
               ]
             }) =~ "4行目へ移動"

      view |> element("#clear-test-results-button") |> render_click()
      assert_push_event(view, "prolog:diagnostics", %{markers: []})
      refute has_element?(view, "#editor-diagnostics-bar")

      # 4. ビルド実行中の cancel_build で前回の :build 診断が消去されること
      assert inject_diag.("build", %{
               build_status: :running,
               diagnostics: [
                 %{
                   source: :build,
                   severity: :error,
                   line: 6,
                   column: 2,
                   end_column: nil,
                   message: "build err"
                 }
               ]
             }) =~ "6:2へ移動"

      view |> element("#cancel-build-button") |> render_click()
      assert_push_event(view, "prolog:diagnostics", %{markers: []})
      refute has_element?(view, "#editor-diagnostics-bar")

      # 5. 出力タブの clear_output で他ソース（:build）の診断は誤って消さず、:consult 診断のみ消去すること
      assert inject_diag.("output", %{
               diagnostics: [
                 %{
                   source: :build,
                   severity: :error,
                   line: 7,
                   column: 1,
                   end_column: nil,
                   message: "keep build"
                 }
               ]
             }) =~ "7:1へ移動"

      view |> element("#clear-output-button") |> render_click()
      refute_push_event(view, "prolog:diagnostics", %{})
      assert has_element?(view, "#editor-diagnostics-bar")

      assert inject_diag.("output", %{
               diagnostics: [
                 %{
                   source: :consult,
                   severity: :error,
                   line: 8,
                   column: 1,
                   end_column: nil,
                   message: "consult err"
                 }
               ]
             }) =~ "8:1へ移動"

      view |> element("#clear-output-button") |> render_click()
      assert_push_event(view, "prolog:diagnostics", %{markers: []})
      refute has_element?(view, "#editor-diagnostics-bar")

      # 6. 非同期タスクの {:error, _} / {:exit, _} 経路でも該当ソースの古い診断が消去されること
      live_socket = :sys.get_state(view.pid).socket

      socket_with_test_diag =
        live_socket
        |> Phoenix.Component.assign(:test_run_seq, 1)
        |> Phoenix.Component.assign(:test_status, :running)
        |> Phoenix.Component.assign(:diagnostics, [
          %{source: :test, severity: :error, line: 2, column: 1, end_column: nil, message: "old"}
        ])

      {:noreply, cleared_test_err} =
        MosaIdeWeb.EditorLive.handle_async(
          :run_tests,
          {:ok, {1, {:error, :timeout}}},
          socket_with_test_diag
        )

      assert cleared_test_err.assigns.diagnostics == []

      socket_with_build_diag =
        live_socket
        |> Phoenix.Component.assign(:build_run_seq, 1)
        |> Phoenix.Component.assign(:build_status, :running)
        |> Phoenix.Component.assign(:diagnostics, [
          %{source: :build, severity: :error, line: 3, column: 1, end_column: nil, message: "old"}
        ])

      {:noreply, cleared_build_err} =
        MosaIdeWeb.EditorLive.handle_async(
          :run_build,
          {:ok, {1, {:error, :timeout}}},
          socket_with_build_diag
        )

      assert cleared_build_err.assigns.diagnostics == []

      socket_with_debug_diag =
        live_socket
        |> Phoenix.Component.assign(:debug_run_seq, 1)
        |> Phoenix.Component.assign(:debug_busy?, true)
        |> Phoenix.Component.assign(:diagnostics, [
          %{
            source: :debug,
            severity: :error,
            line: 5,
            column: 1,
            end_column: nil,
            message: "old"
          }
        ])

      {:noreply, cleared_debug_err} =
        MosaIdeWeb.EditorLive.handle_async(
          :run_debug,
          {:ok, {1, :start, {:error, :timeout}}},
          socket_with_debug_diag
        )

      assert cleared_debug_err.assigns.diagnostics == []
    end

    test "編集・プリセット変更前の実行結果は各パネルに残し、現在の診断を上書きしない", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor")

      socket =
        :sys.get_state(view.pid).socket
        |> Phoenix.Component.assign(
          run_seq: 1,
          test_run_seq: 2,
          debug_run_seq: 3,
          build_run_seq: 4,
          status: :running,
          test_status: :running,
          debug_busy?: true,
          build_status: :running
        )

      message = "main.pl:2:7: old error"
      failed = {:error, {:consult_failed, message}}
      tests = MosaIde.TestRunner.parse_output(1, "", message)
      build = MosaIde.Builder.parse_output(1, "", message)

      for {event, params} <- [
            {"clear_editor_diagnostics", %{}},
            {"load_preset", %{"preset" => "lists", "load_seq" => "1"}}
          ] do
        {:noreply, edited} = MosaIdeWeb.EditorLive.handle_event(event, params, socket)

        {:noreply, query_done} =
          MosaIdeWeb.EditorLive.handle_async(:run_execution, {:ok, {1, failed}}, edited)

        assert query_done.assigns.has_outputs?
        assert query_done.assigns.diagnostics == []

        {:noreply, tests_done} =
          MosaIdeWeb.EditorLive.handle_async(:run_tests, {:ok, {2, {:ok, tests}}}, query_done)

        assert tests_done.assigns.test_status == :failed
        assert tests_done.assigns.diagnostics == []

        {:noreply, debug_done} =
          MosaIdeWeb.EditorLive.handle_async(:run_debug, {:ok, {3, :start, failed}}, tests_done)

        assert debug_done.assigns.debug_phase == :error
        assert debug_done.assigns.diagnostics == []

        # 編集後の再実行は診断を表示でき、以前のビルドの成否にかかわらず保持する。
        rerun = Phoenix.Component.assign(debug_done, :test_run_seq, 3)

        {:noreply, current} =
          MosaIdeWeb.EditorLive.handle_async(:run_tests, {:ok, {3, {:ok, tests}}}, rerun)

        assert [%{source: :test, line: 2}] = current.assigns.diagnostics

        for result <- [build, MosaIde.Builder.parse_output(0, "", "")] do
          {:noreply, done} =
            MosaIdeWeb.EditorLive.handle_async(:run_build, {:ok, {4, {:ok, result}}}, current)

          assert done.assigns.build_status == result.status
          assert done.assigns.diagnostics == current.assigns.diagnostics
        end
      end
    end

    test "診断をソースごとに保持し、成功時は自ソース分だけ差し替えて警告は表示すること", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor")

      build_diag = %{
        source: :build,
        severity: :error,
        line: 5,
        column: 1,
        end_column: nil,
        message: "build err"
      }

      test_diag = %{
        source: :test,
        severity: :error,
        line: 7,
        column: 1,
        end_column: nil,
        message: "test err"
      }

      socket =
        :sys.get_state(view.pid).socket
        |> Phoenix.Component.assign(
          run_seq: 1,
          test_run_seq: 1,
          debug_run_seq: 1,
          build_run_seq: 1,
          status: :running,
          test_status: :running,
          debug_busy?: true,
          build_status: :running,
          diagnostics: [build_diag, test_diag]
        )

      sources_and_lines = fn sock ->
        Enum.map(sock.assigns.diagnostics, &{&1.source, &1.severity, &1.line})
      end

      # 1. consult 成功時はビルド・テストの診断を残し、対象ファイルを明示した警告だけ追加する
      consult_output =
        "Warning: main.pl:2:1: singleton variable X\nmain.pl:3:1: not a warning\nuser output line 9"

      {:noreply, ran} =
        MosaIdeWeb.EditorLive.handle_async(
          :run_execution,
          {:ok, {1, {:ok, consult_output, "true."}}},
          socket
        )

      assert sources_and_lines.(ran) == [
               {:consult, :warning, 2},
               {:build, :error, 5},
               {:test, :error, 7}
             ]

      # 2. テスト合格時は :test の古いエラーだけを警告で差し替える
      passed = %{status: :passed, failures: [], unmatched_stderr: "Warning: main.pl:4:2: unused"}

      {:noreply, tested} =
        MosaIdeWeb.EditorLive.handle_async(:run_tests, {:ok, {1, {:ok, passed}}}, ran)

      assert sources_and_lines.(tested) == [
               {:consult, :warning, 2},
               {:test, :warning, 4},
               {:build, :error, 5}
             ]

      # 3. ビルド成功時は :build の診断だけを消す
      {:noreply, built} =
        MosaIdeWeb.EditorLive.handle_async(
          :run_build,
          {:ok, {1, {:ok, MosaIde.Builder.parse_output(0, "", "")}}},
          tested
        )

      assert sources_and_lines.(built) == [{:consult, :warning, 2}, {:test, :warning, 4}]

      # 4. デバッガの読み込み失敗は :debug として追加され、出力タブのクリアでは消えない
      {:noreply, debugged} =
        MosaIdeWeb.EditorLive.handle_async(
          :run_debug,
          {:ok, {1, :start, {:error, {:consult_failed, "main.pl:3:5: syntax error"}}}},
          built
        )

      assert {:debug, :error, 3} in sources_and_lines.(debugged)

      {:noreply, output_cleared} =
        MosaIdeWeb.EditorLive.handle_event("clear_output", %{}, debugged)

      assert sources_and_lines.(output_cleared) == [{:debug, :error, 3}, {:test, :warning, 4}]

      # 5. 同じ読み込み経路であるクエリ実行が成功すると :debug の読み込み診断も消える
      {:noreply, rerun} =
        MosaIdeWeb.EditorLive.handle_async(
          :run_execution,
          {:ok, {1, {:ok, "", "true."}}},
          output_cleared
        )

      assert sources_and_lines.(rerun) == [{:test, :warning, 4}]

      # 6. デバッガのクリアは :debug だけを対象とし、:consult 診断を消さない
      consult_diag = %{
        source: :consult,
        severity: :error,
        line: 1,
        column: 1,
        end_column: nil,
        message: "consult err"
      }

      {:noreply, debug_cleared} =
        MosaIdeWeb.EditorLive.handle_event(
          "clear_debug",
          %{},
          Phoenix.Component.assign(rerun,
            debug_busy?: false,
            debug_phase: :error,
            diagnostics: [consult_diag]
          )
        )

      assert debug_cleared.assigns.diagnostics == [consult_diag]
    end

    @tag :requires_mosa
    test "補助平面の文字を含む行でも診断と行ジャンプに mosa の列をそのまま送る", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor")

      view
      |> form("#query-form")
      |> render_submit(%{"query" => %{"code" => "a(😀, X :- Y.\n", "expression" => "true."}})

      _ = render_async(view)

      # ':' はコードポイントで 8 列目。Monaco 用の 9 列目への変換はブラウザ側で一度だけ行う。
      assert_push_event(view, "prolog:diagnostics", %{markers: [%{line: 1, column: 8} | _]})
      view |> element("#reveal-diagnostic-1") |> render_click()
      assert_push_event(view, "prolog:reveal_line", %{line: 1, column: 8})
    end

    @tag :requires_mosa
    test "consult 失敗時に prolog:diagnostics と診断バーを表示し、行ジャンプ・成功時クリアが動作すること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      broken_code = "parent(alice, bob).\nbad_syntax(X :- Y.\n"

      view
      |> form("#query-form")
      |> render_submit(%{
        "query" => %{"code" => broken_code, "expression" => "parent(alice, Who)."}
      })

      _ = render_async(view)

      assert_push_event(view, "prolog:diagnostics", %{
        markers: [%{source: "consult", severity: "error", line: 2} | _]
      })

      assert has_element?(view, "#editor-diagnostics-bar")
      assert has_element?(view, "#reveal-diagnostic-1")

      # 診断ボタンクリックで該当行へジャンプするイベントが送信されること
      view
      |> element("#reveal-diagnostic-1")
      |> render_click()

      assert_push_event(view, "prolog:reveal_line", %{line: 2})

      # 構文を修正して再実行成功するとマーカーと診断バーが自動クリアされること
      fixed_code = "parent(alice, bob).\n"

      view
      |> form("#query-form")
      |> render_submit(%{
        "query" => %{"code" => fixed_code, "expression" => "parent(alice, Who)."}
      })

      _ = render_async(view)

      assert_push_event(view, "prolog:diagnostics", %{markers: []})
      refute has_element?(view, "#editor-diagnostics-bar")
    end

    @tag :requires_mosac
    test "ビルド失敗時に prolog:diagnostics を送信し、clear_build でクリアされること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      broken_code = "parent(alice, bob).\nbad_syntax(X :- Y.\n"

      view
      |> form("#build-form")
      |> render_submit(%{
        "build" => %{
          "code" => broken_code,
          "output_name" => "broken_app",
          "interactive" => "false",
          "debug" => "false",
          "verbose" => "false"
        }
      })

      _ = render_async(view, 30_000)

      assert_push_event(view, "prolog:diagnostics", %{
        markers: [%{source: "build", severity: "error", line: 2} | _]
      })

      assert has_element?(view, "#editor-diagnostics-bar")

      view
      |> element("#clear-build-button")
      |> render_click()

      assert_push_event(view, "prolog:diagnostics", %{markers: []})
      refute has_element?(view, "#editor-diagnostics-bar")
    end
  end

  describe "ファイル入出力ツールバー ＆ サンプルプリセット切替" do
    test "初期マウント時にファイル操作ボタン・隠し file input・全プリセット選択肢が表示されること", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, ~p"/editor")
      doc = LazyHTML.from_fragment(html)

      assert has_element?(view, "#editor-file-toolbar[role=\"toolbar\"]")
      assert has_element?(view, "form#preset-form")
      assert has_element?(view, ~s(#preset-form input[type="hidden"][name="load_seq"]))
      assert has_element?(view, "select#sample-preset-select[name=\"preset\"]")
      assert has_element?(view, "button#load-preset-button[type=\"submit\"]", "サンプル読込")

      assert has_element?(
               view,
               "input#pl-file-input[type=\"file\"][accept=\".pl,.pro,text/plain\"]"
             )

      assert has_element?(view, "button#open-pl-file-button[type=\"button\"]", ".pl を開く")
      assert has_element?(view, "button#download-pl-file-button[type=\"button\"]", "保存 (.pl)")

      assert has_element?(
               view,
               "#editor-file-status[phx-update=\"ignore\"][hidden][role=\"status\"]"
             )

      assert has_element?(view, "#prolog-editor-container[data-max-code-bytes=\"262144\"]")
      assert has_element?(view, "#prolog-query-hint", "Cmd/Ctrl+Enter")

      presets = MosaIdeWeb.EditorLive.sample_presets()
      assert length(presets) == 5

      option_values =
        doc
        |> LazyHTML.query("#sample-preset-select option")
        |> LazyHTML.attribute("value")

      assert option_values == Enum.map(presets, & &1.id)
      assert has_element?(view, "#sample-preset-select option[value=\"family\"][selected]")

      for preset <- presets do
        assert String.valid?(preset.code)
        assert byte_size(preset.code) <= 262_144
        refute String.contains?(preset.code, <<0>>)
        assert String.trim(preset.query) != ""
      end
    end

    test "サンプル読込は要求番号と推奨クエリを Hook に返し、診断をクリアする", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_editor_ids = extract_editor_ids(initial_html)

      for {preset_id, expected_label, expected_code_fragment, expected_query} <- [
            {"dcg", "DCG 文法解析", "sentence --> noun_phrase, verb_phrase.",
             "phrase(sentence, [the, cat, chases, a, mouse])."},
            {"japanese", "日本語述語", "親(太郎, 花子).", "先祖(太郎, Who)."},
            {"lists", "リスト操作・再帰", "my_reverse(List, Reversed)",
             "my_reverse([1, 2, 3, 4], Reversed)."},
            {"unit_test", "test/3 単体テスト", "test(factorial_five,", "factorial(5, Result)."},
            {"family", "親子関係（基本）", "grandparent(X, Z)", "grandparent(alice, Who)."}
          ] do
        html =
          view
          |> form("#preset-form", %{"preset" => preset_id})
          |> render_submit(%{"load_seq" => "42"})

        assert_push_event(view, "prolog:diagnostics", %{markers: []})

        assert_push_event(view, "prolog:load_preset", %{
          load_seq: "42",
          id: ^preset_id,
          label: ^expected_label,
          code: code,
          query: ^expected_query
        })

        assert String.contains?(code, expected_code_fragment)

        # 応答が最新かを Hook が判定する前に DOM 差分でクエリを上書きしない。
        for id <- ["prolog-query", "debug-expression"] do
          assert has_element?(view, ~s|input##{id}[value="grandparent(alice, Who)."]|)
        end

        assert has_element?(
                 view,
                 "#sample-preset-select option[value=\"#{preset_id}\"][selected]"
               )

        assert extract_editor_ids(html) == initial_editor_ids
      end
    end

    test "存在しないプリセット ID や不正ペイロードは安全に無視されること", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor")

      _ =
        view
        |> element("#preset-form")
        |> render_submit(%{"preset" => "non_existent", "load_seq" => "1"})

      refute_push_event(view, "prolog:load_preset", %{})

      _ = render_hook(view, "load_preset", %{"preset" => 123, "load_seq" => "1"})
      _ = render_hook(view, "load_preset", %{"preset" => "lists", "load_seq" => []})
      _ = render_hook(view, "load_preset", %{})
      refute_push_event(view, "prolog:load_preset", %{})

      doc = view |> render() |> LazyHTML.from_fragment()

      assert doc |> LazyHTML.query("input#prolog-query") |> LazyHTML.attribute("value") == [
               "grandparent(alice, Who)."
             ]
    end

    test "clear_editor_diagnostics は毎回要求番号を返し、診断があるときだけマーカーを消去すること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      # 先の応答が届かなかった場合でも、次のクリア要求に対応する応答を識別できる。
      _ = render_hook(view, "clear_editor_diagnostics", %{"clear_seq" => 41})
      assert_push_event(view, "prolog:diagnostics_cleared", %{clear_seq: 41})
      refute_push_event(view, "prolog:diagnostics", %{})

      # 診断が入った状態を擬似的に設定し、clear_editor_diagnostics でクリアされることを確認する
      :sys.replace_state(view.pid, fn state ->
        diagnostic = %{
          source: :consult,
          severity: :error,
          line: 2,
          column: 1,
          end_column: nil,
          message: "構文エラー"
        }

        put_in(state.socket.assigns[:diagnostics], [diagnostic])
      end)

      _ = render_hook(view, "clear_editor_diagnostics", %{"clear_seq" => 42})
      assert_push_event(view, "prolog:diagnostics", %{markers: []})
      assert_push_event(view, "prolog:diagnostics_cleared", %{clear_seq: 42})
      refute has_element?(view, "#editor-diagnostics-bar")
    end

    @tag :requires_mosa
    test "全サンプルプリセットが実際の mosa で正常実行できること", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor")

      for preset <- MosaIdeWeb.EditorLive.sample_presets() do
        view
        |> form("#query-form")
        |> render_submit(%{
          "query" => %{
            "code" => preset.code,
            "expression" => preset.query
          }
        })

        _ = render_async(view, 10_000)
        refute has_element?(view, "#editor-diagnostics-bar")
        refute has_element?(view, "#output-panel [data-kind=\"error\"]")
      end
    end

    @tag :requires_mosatest
    test "unit_test プリセットが実際の mosatest で全件成功すること", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor")

      unit_test_preset =
        Enum.find(MosaIdeWeb.EditorLive.sample_presets(), &(&1.id == "unit_test"))

      view
      |> form("#test-runner-form")
      |> render_submit(%{"test_run" => %{"code" => unit_test_preset.code}})

      rendered = render_async(view, 10_000)
      assert rendered =~ "すべてのテストが合格しました。"
      assert has_element?(view, "#test-result-status-badge", "合格")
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

  defp find_os_pid_for_work_dir(work_dir) do
    # async テスト並行実行中に BEAM VM 全体の CWD を書き換えないよう、子プロセスで物理パスを解決する
    {canonical_work_dir_out, 0} = System.cmd("pwd", ["-P"], cd: work_dir)
    canonical_work_dir = String.trim(canonical_work_dir_out)

    Port.list()
    |> Enum.flat_map(fn port ->
      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} when is_integer(os_pid) -> [os_pid]
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.find(fn os_pid ->
      os_process_cwd(os_pid) == {:ok, canonical_work_dir}
    end)
  end

  defp os_process_cwd(os_pid) do
    case File.read_link("/proc/#{os_pid}/cwd") do
      {:ok, cwd} ->
        {:ok, cwd}

      {:error, _reason} ->
        case System.find_executable("lsof") do
          nil ->
            :error

          lsof_bin ->
            {output, status} =
              System.cmd(
                lsof_bin,
                ["-w", "-a", "-p", Integer.to_string(os_pid), "-d", "cwd", "-Fn"],
                stderr_to_stdout: true
              )

            if status == 0 do
              output
              |> String.split("\n", trim: true)
              |> Enum.find_value(:error, fn
                "n" <> path when path != "" -> {:ok, path}
                _other -> nil
              end)
            else
              :error
            end
        end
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

  defp heavy_build_code(marker) do
    # C++ 生成およびコンパイルに数秒かかり、実行中状態とプロセス回収を安定して観測できるコードを生成する
    clauses =
      Enum.map_join(1..200, "\n", fn i ->
        "step_#{i}(X, Y) :- Y is X + #{i}."
      end)

    calls =
      Enum.map_join(1..200, ",\n    ", fn i ->
        "step_#{i}(V#{i - 1}, V#{i})"
      end)

    """
    % #{marker}
    :- initialization(main, main).

    #{clauses}

    main :-
        V0 = 0,
        #{calls},
        write(V200),
        nl.
    """
  end

  defp find_build_work_dir_by_marker(marker) do
    Path.join([System.tmp_dir!(), "mosa_ide_build_*", "main.pl"])
    |> Path.wildcard()
    |> Enum.find_value(fn main_pl ->
      case File.read(main_pl) do
        {:ok, content} ->
          if String.contains?(content, marker), do: Path.dirname(main_pl), else: nil

        {:error, _reason} ->
          nil
      end
    end)
  end

  defp find_descendant_os_pids(root_pid) when is_integer(root_pid) do
    case System.find_executable("ps") do
      nil ->
        []

      ps_bin ->
        {output, status} = System.cmd(ps_bin, ["-e", "-o", "pid=,ppid="], stderr_to_stdout: true)

        if status == 0 do
          children_by_parent =
            output
            |> String.split("\n", trim: true)
            |> Enum.reduce(%{}, fn line, acc ->
              case String.split(line) do
                [pid_str, ppid_str] ->
                  with {pid, ""} <- Integer.parse(pid_str),
                       {ppid, ""} <- Integer.parse(ppid_str) do
                    Map.update(acc, ppid, [pid], &[pid | &1])
                  else
                    _ -> acc
                  end

                _ ->
                  acc
              end
            end)

          collect_descendant_pids([root_pid], children_by_parent, MapSet.new(), [])
        else
          []
        end
    end
  end

  defp collect_descendant_pids([], _children_by_parent, _visited, acc), do: acc

  defp collect_descendant_pids([pid | rest], children_by_parent, visited, acc) do
    children =
      children_by_parent
      |> Map.get(pid, [])
      |> Enum.reject(&MapSet.member?(visited, &1))

    new_visited = Enum.reduce(children, visited, &MapSet.put(&2, &1))
    collect_descendant_pids(children ++ rest, children_by_parent, new_visited, children ++ acc)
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
