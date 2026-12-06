defmodule MosaIde.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      MosaIdeWeb.Telemetry,
      {DNSCluster, query: Application.get_env(:mosa_ide, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: MosaIde.PubSub},
      MosaIde.BuildArtifactStore,
      # Start a worker by calling: MosaIde.Worker.start_link(arg)
      # {MosaIde.Worker, arg},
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
