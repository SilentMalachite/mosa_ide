defmodule MosaIdeWeb.EditorLiveTest do
  use MosaIdeWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias MosaIde.{DebugSession, Session}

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

      assert has_element?(view, "h2#results-pane-heading", "出力結果・テスト結果・デバッガ")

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
      assert has_element?(view, "#test-running-indicator")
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
      assert has_element?(view, "#test-running-indicator")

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
