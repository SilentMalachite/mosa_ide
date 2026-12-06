defmodule MosaIdeWeb.Router do
  use MosaIdeWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {MosaIdeWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :download do
    plug :put_secure_browser_headers
  end

  pipeline :editor_json do
    plug :put_secure_browser_headers
  end

  scope "/", MosaIdeWeb do
    pipe_through :browser

    get "/", PageController, :home
    live "/editor", EditorLive
  end

  scope "/", MosaIdeWeb do
    pipe_through :download

    get "/builds/:token/download", BuildArtifactController, :download
  end

  scope "/", MosaIdeWeb do
    pipe_through :editor_json

    get "/editor/completions", CompletionController, :index
  end

  # Other scopes may use custom stacks.
  # scope "/api", MosaIdeWeb do
  #   pipe_through :api
  # end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:mosa_ide, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: MosaIdeWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end
end
