defmodule MosaIde.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      MosaIdeWeb.Telemetry,
      {Phoenix.PubSub, name: MosaIde.PubSub},
      MosaIde.BuildArtifactStore,
      # セッション・隔離ワーカーを Endpoint より先に起動し、停止時は Endpoint 終了後に
      # 各プロセスの terminate/2（mosa の強制終了と一時ディレクトリ削除）完了を待機する
      Supervisor.child_spec(
        {DynamicSupervisor, name: MosaIde.SessionSupervisor, strategy: :one_for_one},
        id: MosaIde.SessionSupervisor
      ),
      Supervisor.child_spec(
        {Task.Supervisor, name: MosaIde.WorkerSupervisor},
        id: MosaIde.WorkerSupervisor
      ),
      # Start to serve requests, typically the last entry
      MosaIdeWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: MosaIde.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    MosaIdeWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
