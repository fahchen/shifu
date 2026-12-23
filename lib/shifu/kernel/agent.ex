defmodule Shifu.Kernel.Agent do
  @moduledoc """
  The process that owns a Session and is the only one to write to its Tape.

  It takes one message at a time. Each one leads to at most one group of
  entries, and the sender gets an answer once that group is written. What to do
  next is decided afterwards, with an `:advance` that this process sends to
  itself: it lines up behind everything that has already arrived, so a stop that
  is waiting takes effect before the next call.

  ## When the Tape can't be written

  Whether the group was written is unknown then, or somebody else is writing.
  Either way this process forgets everything it knows and computes the Session
  again from the Tape. It does so without exiting: a storage that is down for a
  while would otherwise use up the restarts of the supervisor and take the
  running calls with it. After a crash of this process the same code runs.
  """

  use GenServer

  require Logger

  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Round
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.Kernel.Subscribers
  alias Shifu.PluginCrash

  # This many proposals in a row, without a message in between, are a mistake.
  @max_steps 100
  @max_delay 5_000
  @idle %{held: [], wait: nil, after: nil}

  # kernel is nil as long as the Session can't be computed.
  @enforce_keys [:initial, :tape, :subscribers, :snapshot_every]
  defstruct [
    :initial,
    :kernel,
    :tape,
    :subscribers,
    :snapshot_every,
    :timer,
    snapshot_position: 0,
    idle: @idle,
    steps: 0,
    failures: 0,
    advancing?: false,
    plugin_monitors: %{}
  ]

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

    agent = %__MODULE__{
      initial: state,
      tape: Keyword.fetch!(opts, :tape),
      subscribers: Subscribers.new(state.session.id),
      snapshot_every: Keyword.fetch!(opts, :snapshot_every)
    }

    modules = Enum.map(state.config.plugins, & &1.module)
    {:ok, Enum.reduce(modules, agent, &watch_plugin(&2, &1)), {:continue, :rebuild}}
  end

  @impl GenServer
  def handle_continue(:rebuild, agent), do: {:noreply, rebuild(agent)}

  @impl GenServer
  def handle_call({:subscribe, pid, from}, _from, agent) do
    agent = %{agent | subscribers: Subscribers.add(agent.subscribers, pid, from)}
    {:reply, :ok, catch_up(agent)}
  end

  def handle_call(:status, _from, agent), do: {:reply, status(agent), agent}

  def handle_call(_request, _from, %{kernel: nil} = agent),
    do: {:reply, {:error, :rebuilding}, agent}

  def handle_call({:take, entry}, _from, agent) do
    {reply, agent} = take(%{agent | steps: 0}, entry)
    {:reply, reply, agent}
  end

  def handle_call(:ask_again, _from, agent), do: {:reply, :ok, advance(%{agent | steps: 0})}

  @impl GenServer
  def handle_cast({:plugin_started, module}, agent), do: {:noreply, watch_plugin(agent, module)}

  @impl GenServer
  def handle_info(:rebuild, agent), do: {:noreply, rebuild(agent)}
  def handle_info(:advance, agent), do: {:noreply, step(%{agent | advancing?: false})}
  def handle_info(:wake, agent), do: {:noreply, advance(%{agent | steps: 0})}

  def handle_info({:DOWN, monitor, :process, pid, _reason}, agent) do
    case Map.pop(agent.plugin_monitors, monitor) do
      {nil, _monitors} ->
        {:noreply, %{agent | subscribers: Subscribers.remove(agent.subscribers, pid)}}

      {module, monitors} ->
        {:noreply,
         notify(%{agent | plugin_monitors: monitors}, {:plugin_processes_stopped, module})}
    end
  end

  # An adapter that ran into a timeout may still get its answer.
  def handle_info(_late, agent), do: {:noreply, agent}

  # From the Tape to the state, also after a crash of this process.

  defp rebuild(agent) do
    case Storage.rebuild(agent.tape, agent.initial, now()) do
      {:ok, draft} ->
        agent = %{agent | kernel: draft.state, idle: @idle, steps: 0}
        agent = notify_all(agent, draft.notices)
        agent |> Map.put(:snapshot_position, position(agent)) |> catch_up() |> advance()

      {:error, reason} ->
        Logger.warning("shifu can't read the Tape of #{session_id(agent)}: #{inspect(reason)}")
        rebuild_later(agent)
    end
  end

  # Right away after the first failure, then less and less often. Only a group
  # that was written shows that things work again.
  defp rebuild_later(agent) do
    Process.send_after(self(), :rebuild, delay(agent.failures))
    %{agent | kernel: nil, failures: agent.failures + 1}
  end

  defp delay(0), do: 0
  defp delay(failures), do: min(50 * Integer.pow(2, min(failures, 10)), @max_delay)

  # From outside

  defp take(agent, entry) do
    case Round.take(agent.kernel, entry, now()) do
      {:ok, draft} -> write(agent, draft)
      {{:error, {:duplicate, _position}}, _draft} -> {:ok, agent}
      {{:rejected, reason}, draft} -> {{:rejected, reason}, keep(agent, draft)}
      {{:crash, crash}, draft} -> {{:error, crash}, keep(agent, draft)}
    end
  end

  # What to do next

  defp advance(%{advancing?: true} = agent), do: agent

  defp advance(agent) do
    send(self(), :advance)
    %{agent | advancing?: true}
  end

  defp step(%{kernel: nil} = agent), do: agent

  defp step(%{steps: @max_steps} = agent) do
    agent = notify(agent, {:too_many_steps, @max_steps})
    %{agent | idle: %{@idle | wait: {:too_many_steps, @max_steps}}}
  end

  defp step(agent) do
    agent = cancel_timer(agent)

    case Round.next(agent.kernel, now()) do
      {:write, draft} ->
        {_reply, agent} = write(%{agent | steps: agent.steps + 1, idle: @idle}, draft)
        agent

      {:idle, idle, draft} ->
        start_timer(keep(%{agent | idle: idle}, draft), idle.after)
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

  # To the Tape

  defp write(agent, draft) do
    entries = Draft.entries(draft)

    case Storage.append(agent.tape, position(agent), entries) do
      :ok ->
        agent = keep(%{agent | failures: 0}, draft)
        agent = %{agent | subscribers: Subscribers.send_entries(agent.subscribers, entries)}
        {:ok, agent |> snapshot() |> advance()}

      {:error, reason} ->
        Logger.warning(
          "shifu can't write to the Tape of #{session_id(agent)}: #{inspect(reason)}"
        )

        {{:error, reason}, rebuild_later(agent)}
    end
  end

  # Takes over the state of a draft. Its entries are written, or there are none.
  defp keep(agent, draft), do: notify_all(%{agent | kernel: draft.state}, draft.notices)

  defp snapshot(agent) do
    if position(agent) - agent.snapshot_position >= agent.snapshot_every do
      with {:error, reason} <- Storage.save_snapshot(agent.tape, agent.kernel) do
        Logger.warning("shifu can't save a snapshot of #{session_id(agent)}: #{inspect(reason)}")
      end

      %{agent | snapshot_position: position(agent)}
    else
      agent
    end
  end

  # To those who follow the Session

  # Reads what somebody doesn't have yet. If that fails they get it after the
  # Session has been computed again.
  defp catch_up(%{kernel: nil} = agent), do: agent

  defp catch_up(agent) do
    case Subscribers.behind(agent.subscribers, position(agent)) do
      nil ->
        agent

      from ->
        case Storage.read(agent.tape, from) do
          {:ok, entries} ->
            %{agent | subscribers: Subscribers.send_entries(agent.subscribers, entries)}

          {:error, reason} ->
            Logger.warning(
              "shifu can't read the Tape of #{session_id(agent)}: #{inspect(reason)}"
            )

            rebuild_later(agent)
        end
    end
  end

  defp notify_all(agent, notices),
    do: notices |> Enum.reverse() |> Enum.reduce(agent, &notify(&2, &1))

  defp notify(agent, notice) do
    log(agent, notice)
    :ok = Subscribers.send_notice(agent.subscribers, notice)
    agent
  end

  defp log(agent, {:plugin_crashed, %PluginCrash{} = crash}) do
    Logger.error(fn ->
      "#{inspect(crash.plugin)}.#{crash.callback} broke in the Session #{session_id(agent)}: " <>
        inspect(crash.reason) <> "\n" <> Exception.format_stacktrace(crash.stacktrace)
    end)
  end

  defp log(agent, notice),
    do: Logger.warning("shifu Session #{session_id(agent)}: #{inspect(notice)}")

  defp status(%{kernel: nil}), do: %{state: :rebuilding}

  defp status(%{kernel: %State{session: session} = kernel} = agent) do
    %{
      state: :ready,
      position: session.position,
      run: session.run,
      calls: Map.filter(session.calls, fn {_id, call} -> call.outcome == nil end),
      held: agent.idle.held,
      wait: agent.idle.wait,
      broken: Map.values(kernel.broken),
      assigns: session.assigns
    }
  end

  # The supervisor of a plugin's own processes gives up after too many crashes.
  defp watch_plugin(agent, module) do
    case Names.whereis({:plugin, session_id(agent), module}) do
      nil -> agent
      pid -> put_in(agent.plugin_monitors[Process.monitor(pid)], module)
    end
  end

  defp position(agent), do: agent.kernel.session.position
  defp session_id(agent), do: agent.initial.session.id
  defp now, do: DateTime.utc_now()
end
