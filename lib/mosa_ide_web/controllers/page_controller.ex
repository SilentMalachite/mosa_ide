defmodule MosaIdeWeb.PageController do
  use MosaIdeWeb, :controller

  def home(conn, _params) do
    # トップページへのアクセスは直接 IDE 画面へ案内する
    redirect(conn, to: ~p"/editor")
  end
end
