defmodule AttestoMCP.Server.Application do
  @moduledoc false
  use Application

  alias AttestoMCP.Server.Schema

  @impl true
  def start(_type, _args) do
    children = [
      %{
        id: AttestoMCP.Server.SessionCluster,
        start: {:pg, :start_link, [AttestoMCP.Server.SessionCluster]},
        type: :worker
      },
      AttestoMCP.Server.Schema.Cache,
      {Registry, keys: :duplicate, name: AttestoMCP.Server.Events.wakeups()},
      {DynamicSupervisor, strategy: :one_for_one, name: AttestoMCP.Server.DynamicSupervisor}
    ]

    with :ok <- Schema.initialize_meta_schemas() do
      Supervisor.start_link(children, strategy: :one_for_one, name: __MODULE__)
    end
  end
end
