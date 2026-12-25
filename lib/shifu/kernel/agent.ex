defmodule Shifu.Kernel.Agent do
  @moduledoc """
  The process that owns a Session and is the only one to write to its Tape.

  It takes one message at a time. Each one leads to at most one group of
  entries, and the sender gets an answer once that group is written. What to do
  next is decided afterwards, with an `:advance` that this process sends to
  itself: it lines up behind everything that has already arrived, so a stop that
  is waiting takes effect before the next call starts.

  Plugins run in another process, see `Shifu.Kernel.Rounds`. This one waits for
  them, but not when a stop arrives.

  When the Tape can't be written, this process computes the Session again from
  the Tape without exiting. A storage that is down for a while would otherwise
  use up the restarts of the supervisor and take the running calls with it.
  After a crash of this process the same code runs.
  """

  use GenServer
  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Round
  alias Shifu.Kernel.Rounds
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Status
  alias Shifu.Kernel.Subscribers
  alias Shifu.Plugin

  # This many proposals in a row, without a message in between, are a mistake.
  @max_steps 100

  typed_structor do
    field :runtime, Runtime.t(), enforce: true
    field :timer, reference()
    field :plugins, %{optional(reference()) => module()}, default: %{}
  end

  @doc """
  Starts the process.

    * `:state` - the state for an empty Tape
    * `:tape` - where the entries are
    * `:snapshot_every` - number of entries between two snapshots
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :state).session.id
    GenServer.start_link(__MODULE__, opts, name: Names.via({:agent, session_id}))
  end

  @impl GenServer
  def init(opts) do
    state = Keyword.fetch!(opts, :state)
    session_id = state.session.id

    runtime = %Runtime{
      initial: state,
      tape: Keyword.fetch!(opts, :tape),
      subscribers: Subscribers.new(session_id),
      snapshot_every: Keyword.fetch!(opts, :snapshot_every)
    }

    modules = Enum.map(state.config.plugins, & &1.module)
    agent = Enum.reduce(modules, %__MODULE__{runtime: runtime}, &watch_plugin(&2, &1))
    {:ok, agent, {:continue, :rebuild}}
  end

  @impl GenServer
  def handle_continue(:rebuild, agent), do: {:noreply, rebuild(agent)}

  @impl GenServer
  def handle_call({:subscribe, pid, from}, _from, agent),
    do: {:reply, :ok, update(agent, &Runtime.subscribe(&1, pid, from))}

  def handle_call(:status, _from, agent), do: {:reply, Status.of(agent.runtime), agent}

  def handle_call(_request, _from, %{runtime: %{kernel: nil}} = agent),
    do: {:reply, {:error, :rebuilding}, agent}

  def handle_call(request, _from, agent) do
    {reply, runtime} = request(request, %{agent.runtime | steps: 0})
    {:reply, reply, %{agent | runtime: runtime}}
  end

  @impl GenServer
  def handle_cast({:plugin_started, module}, agent), do: {:noreply, watch_plugin(agent, module)}

  @impl GenServer
  def handle_info(:rebuild, agent), do: {:noreply, rebuild(agent)}
  def handle_info(:wake, agent), do: {:noreply, message(agent, &Runtime.advance/1)}
  def handle_info(:ask_later, agent), do: {:noreply, message(agent, &Runtime.ask_again/1)}

  def handle_info(:advance, agent),
    do: {:noreply, agent |> update(&%{&1 | advancing?: false}) |> step()}

  def handle_info({:DOWN, monitor, :process, pid, _reason}, agent) do
    case Map.pop(agent.plugins, monitor) do
      {nil, _plugins} ->
        {:noreply, update(agent, &gone(&1, pid))}

      {module, plugins} ->
        agent = %{agent | plugins: plugins}
        {:noreply, update(agent, &Runtime.notify(&1, {:plugin_processes_stopped, module}))}
    end
  end

  # An adapter that ran into a timeout may still get its answer.
  def handle_info(_late, agent), do: {:noreply, agent}

  defp gone(runtime, pid),
    do: %{runtime | subscribers: Subscribers.remove(runtime.subscribers, pid)}

  defp request({:take, entry}, runtime), do: Runtime.take(runtime, entry)
  defp request({:stop, entry}, runtime), do: Runtime.stop(runtime, entry)
  defp request(:ask_again, runtime), do: {:ok, Runtime.ask_again(runtime)}

  defp rebuild(agent) do
    {_result, runtime} = Runtime.rebuild(agent.runtime)
    %{agent | runtime: runtime}
  end

  # What to do next.

  defp step(%{runtime: %{kernel: nil}} = agent), do: agent

  defp step(agent) do
    agent = cancel_timer(agent)

    if Plugin.stopping?(agent.runtime.kernel.session),
      do: finish_stopped(agent),
      else: ask_plugins(agent)
  end

  # Nothing starts in a Run that is being stopped. It ends here, whatever plugins
  # do.
  defp finish_stopped(%{runtime: runtime} = agent) do
    entry = Entry.run_finished(:stopped)

    case Rules.check(runtime.kernel.session, entry) do
      :ok -> %{agent | runtime: runtime |> Runtime.force([entry]) |> elem(1)}
      {:error, :busy} -> %{agent | runtime: %{runtime | idle: Runtime.idle()}}
    end
  end

  defp ask_plugins(%{runtime: %{steps: @max_steps}} = agent) do
    notice = {:too_many_steps, @max_steps}
    update(agent, &Runtime.notify(%{&1 | idle: %{Runtime.idle() | wait: notice}}, notice))
  end

  defp ask_plugins(%{runtime: runtime} = agent) do
    case Rounds.run(%{runtime | idle: Runtime.idle()}, [:propose], &next/2) do
      {:stuck, _reason, runtime} ->
        %{agent | runtime: runtime}

      {:write, draft, runtime} ->
        {_reply, runtime} = Runtime.write(%{runtime | steps: runtime.steps + 1}, draft)
        %{agent | runtime: runtime}

      {{:idle, idle}, _draft, runtime} ->
        start_timer(%{agent | runtime: %{runtime | idle: idle}}, idle.after)
    end
  end

  defp next(state, at) do
    case Round.next(state, at) do
      {:write, draft} -> {:write, draft}
      {:idle, idle, draft} -> {{:idle, idle}, draft}
    end
  end

  defp start_timer(agent, nil), do: agent

  defp start_timer(agent, after_ms),
    do: %{agent | timer: Process.send_after(self(), :wake, after_ms)}

  defp cancel_timer(%{timer: nil} = agent), do: agent

  defp cancel_timer(agent) do
    Process.cancel_timer(agent.timer)
    %{agent | timer: nil}
  end

  # The supervisor of a plugin's own processes gives up after too many crashes.
  defp watch_plugin(agent, module) do
    case Names.whereis({:plugin, Runtime.session_id(agent.runtime), module}) do
      nil -> agent
      pid -> put_in(agent.plugins[Process.monitor(pid)], module)
    end
  end

  # Something happened, so plugins may propose again as often as before.
  defp message(agent, fun), do: update(agent, &fun.(%{&1 | steps: 0}))
  defp update(agent, fun), do: %{agent | runtime: fun.(agent.runtime)}
end
