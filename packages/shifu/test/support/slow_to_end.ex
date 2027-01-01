defmodule Shifu.SlowToEnd do
  @moduledoc """
  A plugin with a process that takes as long to end as the test says.

  Its option `:test` hears `{:started, pid}`, and `{:ending, pid}` once the process
  is to end, which it does when it is sent `:end` or the test is over.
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
      # Once the test is over there is nobody left to say when.
      monitor = Process.monitor(test)

      receive do
        :end -> :ok
        {:DOWN, ^monitor, :process, _test, _reason} -> :ok
      end
    end
  end

  @impl Shifu.Plugin
  def init(_thread, opts) do
    start = {Server, :start_link, [Shifu.Held.pid(opts[:test])]}
    # Its supervisor waits for as long as it takes.
    %{children: [%{id: Server, start: start, shutdown: :infinity}]}
  end
end
