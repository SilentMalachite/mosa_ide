defmodule MosaIdeWeb.PageControllerTest do
  use MosaIdeWeb.ConnCase

  test "GET / は /editor へリダイレクトし、ヘッダに不要なホームリンクを含まない", %{conn: conn} do
    conn = get(conn, ~p"/")
    assert redirected_to(conn, 302) == ~p"/editor"

    editor_conn = get(recycle(conn), ~p"/editor")
    body = html_response(editor_conn, 200)
    assert body =~ "Mosa-Prolog IDE"
    refute body =~ ~s(href="/")
  end
end
