defmodule Shifu.SlowToEnd do
  @moduledoc """
  A plugin with a process that takes as long to end as the test says.

  Its option `:test` hears `{:started, pid}`, and `{:ending, pid}` once the process
  is to end, which it does when it is sent `:end`.
  """

  use Shifu.Plugin

  defmodule Server do
    @moduledoc false
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl GenServer
    def init(test) do
      Process.flag(:trap_exit, true)
      send(test, {:started, self()})
      {:ok, test}
    end

    @impl GenServer
    def terminate(_reason, test) do
      send(test, {:ending, self()})

      receive do
        :end -> :ok
      end
    end
  end

  @impl Shifu.Plugin
  def init(_agent, opts) do
    test = Shifu.Held.pid(opts[:test])
    %{children: [%{id: Server, start: {Server, :start_link, [test]}}]}
  end
end
