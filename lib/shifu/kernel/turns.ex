defmodule Shifu.Kernel.Turns do
  @moduledoc """
  Has all calls of `Shifu.start_session/1` and `Shifu.close_session/1` for one ID take
  turns.

  Whoever starts a Session that is just being closed waits until it is gone, and
  whoever starts one that somebody else is starting learns what became of that. Other
  IDs don't wait: each job runs in a task of its own.
  """

  use GenServer

  alias Shifu.Kernel.Crash

  # In milliseconds. Each job comes with the options of its Session, and what is left of
  # those stays in memory until this process collects its garbage.
  @hibernate_after 15_000

  @typep job :: {(-> term()), GenServer.from()}
  @typep state :: %{
           running: %{optional(reference()) => {id :: String.t(), GenServer.from()}},
           waiting: %{optional(id :: String.t()) => :queue.queue(job())}
         }

  @doc "Starts the process. There is one for all Sessions."
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts),
    do: GenServer.start_link(__MODULE__, nil, name: __MODULE__, hibernate_after: @hibernate_after)

  @doc """
  Runs the function once nothing else runs for that ID, and returns what it does.

  It runs to its end even if the caller is gone by then. If it breaks, that is an error.
  """
  @spec run(String.t(), (-> result)) :: result | {:error, {:exit, term()}} when result: term()
  def run(id, fun), do: GenServer.call(__MODULE__, {:run, id, fun}, :infinity)

  @impl GenServer
  def init(_opts), do: {:ok, %{running: %{}, waiting: %{}}}

  @impl GenServer
  def handle_call({:run, id, fun}, from, state) do
    case state.waiting do
      %{^id => jobs} -> {:noreply, put_in(state.waiting[id], :queue.in({fun, from}, jobs))}
      _nobody -> {:noreply, begin(state, id, {fun, from}, :queue.new())}
    end
  end

  @impl GenServer
  def handle_info({ref, result}, state) when is_map_key(state.running, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.running, ref),
      do: {:noreply, ended(state, ref, {:error, {:exit, Crash.without_args(reason)}})}

  # All Sessions of the node would end with this process if it kept breaking.
  def handle_info(_unknown, state), do: {:noreply, state}

  # An ID has a queue as long as a job runs for it.
  @spec begin(state(), String.t(), job(), :queue.queue(job())) :: state()
  defp begin(state, id, {fun, from}, waiting) do
    task = Task.Supervisor.async_nolink(Shifu.Setups, fn -> safely(fun) end)

    %{
      running: Map.put(state.running, task.ref, {id, from}),
      waiting: Map.put(state.waiting, id, waiting)
    }
  end

  # So that the options of a Session, which such an exit may hold, don't get to the log.
  defp safely(fun) do
    fun.()
  catch
    :exit, reason -> {:error, {:exit, Crash.without_args(reason)}}
  end

  defp ended(state, ref, result) do
    {{id, from}, running} = Map.pop!(state.running, ref)
    GenServer.reply(from, result)
    state = %{state | running: running}

    case :queue.out(state.waiting[id]) do
      {{:value, job}, left} -> begin(state, id, job, left)
      {:empty, _nothing} -> %{state | waiting: Map.delete(state.waiting, id)}
    end
  end
end
