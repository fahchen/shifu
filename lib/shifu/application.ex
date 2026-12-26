defmodule Shifu.Application do
  @moduledoc false

  use Application

  # Sessions find their processes through the registry, so they go down with it.
  @impl Application
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: Shifu.Registry},
      # Asks plugins what they bring, before there is a Session, and starts and closes it.
      {Task.Supervisor, name: Shifu.Setups},
      {DynamicSupervisor, strategy: :one_for_one, name: Shifu.Sessions},
      Shifu.Kernel.Turns
    ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: Shifu.Supervisor)
  end
end
