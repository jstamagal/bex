defmodule Bex.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      Bex.Bus,
      Bex.Store,
      {Task.Supervisor, name: Bex.TaskSupervisor},
      Bex.Transport.registry_spec(),
      Bex.Transport.supervisor_spec(),
      Bex.Windows,
      Bex.Hooks
    ]

    opts = [strategy: :one_for_one, name: Bex.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
