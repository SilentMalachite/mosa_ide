defmodule MosaIdeWeb.EditorLiveTest do
  use MosaIdeWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  describe "エディタ画面の初期表示とマウント" do
    test "GET ~p\"/editor\" で HTTP 200 と lang=\"ja\" を返し、LiveView をマウントできること", %{
      conn: conn
    } do
      conn = get(conn, ~p"/editor")
      html = html_response(conn, 200)
      assert html =~ "Mosa-Prolog IDE"
      assert html =~ "エディタ"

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
    test "ラベル関連付け・入力支援無効化属性・maxlength・ボタン種別・ログ領域が正しく設定されていること", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, ~p"/editor")

      assert has_element?(view, "form#query-form")
      assert has_element?(view, "label[for=\"prolog-query\"]", "Prolog クエリ")
      assert has_element?(view, "input#prolog-query[name=\"query[expression]\"]")
      assert has_element?(view, "button#run-query-button[type=\"submit\"]", "実行")
      assert has_element?(view, "button#reset-session-button[type=\"button\"]", "停止 / リセット")
      assert has_element?(view, "button#clear-output-button[type=\"button\"]", "クリア")

      assert has_element?(
               view,
               "#output-panel[phx-hook=\"MosaIdeWeb.EditorLive.OutputAutoScroll\"][role=\"log\"][aria-live=\"polite\"][aria-atomic=\"false\"]"
             )

      assert has_element?(
               view,
               "#output-empty-state",
               "クエリを入力して「実行」を押すと、ここに結果が表示されます。"
             )

      doc = LazyHTML.from_fragment(html)
      input = LazyHTML.query(doc, "input#prolog-query")

      assert LazyHTML.attribute(input, "autocomplete") == ["off"]
      assert LazyHTML.attribute(input, "autocorrect") == ["off"]
      assert LazyHTML.attribute(input, "autocapitalize") == ["none"]
      assert LazyHTML.attribute(input, "spellcheck") == ["false"]
      assert LazyHTML.attribute(input, "enterkeyhint") == ["send"]
      assert LazyHTML.attribute(input, "maxlength") == ["4096"]
      assert LazyHTML.attribute(input, "aria-describedby") == ["prolog-query-hint"]
    end
  end

  describe "イベント操作と耐障害性" do
    test "複数クエリ送信・日本語UTF-8・空入力・クリア・リセットが正しく動作すること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      # 日本語アトムを含むクエリ送信（1件目）
      view
      |> form("#query-form", query: %{expression: "X = こんにちは."})
      |> render_submit()

      assert has_element?(view, "#output-entry-1", "?- X = こんにちは.")
      assert has_element?(view, "#output-entry-1", "バックエンド実行連携は Step 4 で有効化されます。")
      refute has_element?(view, "#output-empty-state")

      # 連続送信（2件目）で順序・ID 一意性が維持されること
      view
      |> form("#query-form", query: %{expression: "Y = world."})
      |> render_submit()

      assert has_element?(view, "#output-entry-1", "?- X = こんにちは.")
      assert has_element?(view, "#output-entry-2", "?- Y = world.")

      # クリアボタンで出力パネルが初期案内へ戻ること
      view
      |> element("#clear-output-button")
      |> render_click()

      refute has_element?(view, "#output-entry-1")
      refute has_element?(view, "#output-entry-2")
      assert has_element?(view, "#output-empty-state")

      # 空白のみのクエリ送信でエラーガイドが表示されること
      view
      |> form("#query-form", query: %{expression: "   "})
      |> render_submit()

      assert has_element?(view, "#output-panel", "クエリを入力してください（例: X = hello.）。")

      # 停止 / リセットボタンで出力が初期化されること
      view
      |> element("#reset-session-button")
      |> render_click()

      refute has_element?(view, "#output-panel", "クエリを入力してください")
      assert has_element?(view, "#output-empty-state")
    end

    test "各イベント実行後もエディタの DOM ID が不変で再マウントされないこと", %{conn: conn} do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      view
      |> form("#query-form", query: %{expression: "X = 1."})
      |> render_submit()

      assert extract_editor_ids(render(view)) == initial_ids

      view |> element("#clear-output-button") |> render_click()
      assert extract_editor_ids(render(view)) == initial_ids

      view |> element("#reset-session-button") |> render_click()
      assert extract_editor_ids(render(view)) == initial_ids
    end

    test "不正・欠損ペイロードを受信してもクラッシュせず、各回個別にエラー出力されエディタ DOM ID が維持されること", %{
      conn: conn
    } do
      {:ok, view, initial_html} = live(conn, ~p"/editor")
      initial_ids = extract_editor_ids(initial_html)

      invalid_payloads = [%{}, %{"query" => %{}}, %{"query" => %{"expression" => 123}}]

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

    test "出力履歴が 100 件を超えた場合、古いエントリから除去され最新 100 件のみ保持されること", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")

      for i <- 1..105 do
        render_hook(view, "run_query", %{"query" => %{"expression" => "X = #{i}."}})
      end

      rendered = render(view)

      items =
        rendered
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#output-list > li")

      assert Enum.count(items) == 100
      refute has_element?(view, "#output-entry-1")
      refute has_element?(view, "#output-entry-5")
      assert has_element?(view, "#output-entry-6", "?- X = 6.")
      assert has_element?(view, "#output-entry-105", "?- X = 105.")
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
end
