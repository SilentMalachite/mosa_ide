defmodule MosaIdeWeb.PageController do
  use MosaIdeWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
