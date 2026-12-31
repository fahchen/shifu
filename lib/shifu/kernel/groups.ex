defmodule Shifu.Kernel.Groups do
  @moduledoc """
  Has groups of entries computed for the thread, one at a time, see `Shifu.Kernel.Group`.

  A group asks plugins, so it runs in a `Task`, which has the `Shifu.Kernel.Plugin` of each
  run its callbacks and waits for the answers. The thread doesn't wait inside a function:
  `run/5` leaves the group in the runtime, along with what to do `then`, and `news/2` goes
  on with that once the task is done. Until then the thread puts the other messages off,
  which keeps them in order, see `Shifu.Kernel.Thread` for what doesn't wait. A stop
  doesn't: it is written at once and the group starts over after it, with whatever it was
  about.

  A group that has no plugin to ask needs no process, and is over right away.

  A group that can't be asked about now waits without a task, and starts over from there:
  while the Session isn't ready, while the Tape can't be written, while the process of a
  plugin isn't there, and while the supervisor of the tasks isn't. A Session that is closed
  ends that one first, before any process of a plugin. So plugins that were asked had all
  their processes, and nothing else is written while they end.

  ## Plugins that break

  The process of a plugin tries a callback again after a while, and the group waits for
  that. So one that ends with a crash has had all tries. The plugin is given up then, see
  `Shifu.Kernel.Runtime.give_up/2`: if the line goes on without it, the group starts over,
  and nobody hears of the crash. Otherwise the crash is what came of the group.

  Before a group, plugins catch up with what is on the Tape, see `Shifu.Kernel.Replay`.
  That goes on in the place of the group, which starts over from there. If a plugin breaks
  on it, all of it is tried again after a while, and the group waits.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.CallFlow
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Plugin
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.Replay
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.State

  typed_structor do
    @typedoc """
    A group that goes on.

      * `task` - what asks the plugins, `nil` while the group waits
      * `timer` - until it starts over by itself
      * `job` - `:replay` while plugins catch up
      * `once?` - each callback has one try, and nobody is given up
      * `again` - starts it over
    """

    field :task, Task.t() | Replay.t()
    field :timer, reference()
    field :job, job() | :replay, enforce: true
    field :once?, boolean(), default: false
    field :then, then(), enforce: true
    field :again, (Runtime.t() -> Runtime.t()), enforce: true
  end

  # In milliseconds, until a group starts over for which something wasn't there.
  @soon 10

  @typedoc "What a group is about. It gets an empty draft once plugins have caught up."
  @type job :: (Draft.t() -> {answer :: term(), Draft.t()})

  @typedoc """
  What to do after a group.

  If its draft has no entries, the runtime has taken over its state already.
  Otherwise this has to write it. The answer `{:crash, crash}` means that a plugin was
  given up, or had its one try, or can't catch up with the Tape.
  """
  @type then :: (result() -> Runtime.t())
  @type result :: {answer :: term(), Draft.t(), Runtime.t()}

  @doc """
  Runs a group, and `then` what comes after it.

  `callbacks` are those a group of this kind starts with. If no plugin has one of
  them, it asks nobody. `once?` says of the state whether what the group is about can't wait
  for a plugin that breaks.
  """
  @spec run(Runtime.t(), [atom()], job(), then(), (State.t() -> boolean())) :: Runtime.t()
  def run(runtime, callbacks, job, then, once? \\ fn _state -> false end)

  def run(%Runtime{group: nil, behind: nil} = runtime, callbacks, job, then, once?) do
    group = %__MODULE__{
      job: job,
      once?: once?.(runtime.kernel),
      then: then,
      again: &run(&1, callbacks, job, then, once?)
    }

    if Names.whereis({:workers, Runtime.line(runtime)}) != nil and
         Enum.all?(callbacks, &(State.plugins(runtime.kernel, &1) == [])),
       do: finish(runtime, group, job.(draft(runtime, group))),
       else: attempt(runtime, group)
  end

  def run(%Runtime{group: nil, behind: {seen, steps}} = runtime, callbacks, job, then, once?) do
    again = &run(&1, callbacks, job, then, once?)
    group = %__MODULE__{job: :replay, then: then, again: again}

    if State.plugins(runtime.kernel, :apply_entry) == [],
      do: caught_up(runtime, group, Replay.without_plugins(seen, steps)),
      else: attempt(runtime, group)
  end

  defp caught_up(runtime, group, draft), do: group.again.(Runtime.keep(runtime, draft))

  defp draft(%{kernel: state} = runtime, %{once?: once?}) do
    line = Runtime.line(runtime)
    draft = Draft.new(state, Runtime.now(), &ask(line, once?, &1, &2, &3, &4))
    %{draft | fresh?: runtime.idle?}
  end

  defp attempt(%{starting?: true} = runtime, group),
    do: %{runtime | group: %{group | task: nil}}

  defp attempt(runtime, group) do
    if group.job == :replay or there?(runtime),
      do: %{runtime | group: %{group | task: start(runtime, group)}},
      else: wait(runtime, group, @soon)
  catch
    # The supervisor of the tasks isn't there.
    :exit, _reason -> wait(runtime, group, @soon)
  end

  # On a new line the processes of the plugins come one after the other, and the first ones
  # needn't be asked for nothing until all are there.
  defp there?(%{kernel: %{config: config, skipped: skipped}} = runtime) do
    line = Runtime.line(runtime)

    Enum.all?(config.plugins, fn plugin ->
      id = PluginConfig.id(plugin)
      is_map_key(skipped, id) or Names.whereis({:plugin, line, id}) != nil
    end)
  end

  defp start(%{behind: {seen, steps}} = runtime, %{job: :replay}),
    do: Replay.start(workers(runtime), seen, steps)

  # The task gets a copy of what its function refers to, so not the whole group.
  defp start(runtime, %{job: job} = group) do
    draft = draft(runtime, group)
    Task.Supervisor.async_nolink(workers(runtime), fn -> compute(job, draft) end)
  end

  defp workers(runtime), do: Names.via({:workers, Runtime.line(runtime)})

  # In the task

  defp compute(job, draft) do
    {:done, job.(draft)}
  catch
    :throw, {__MODULE__, :gone} -> :gone
  end

  # What a draft asks a plugin with, see `t:Shifu.Kernel.Draft.ask/0`.
  defp ask(line, once?, plugin, callback, args, check) do
    job = Callback.job(plugin, callback, args, check)
    job = if once?, do: %{job | max_retries: 0}, else: job

    try do
      Plugin.ask(Names.via({:plugin, line, PluginConfig.id(plugin)}), job)
    catch
      # The process of the plugin broke, or was still to come.
      :exit, _reason -> throw({__MODULE__, :gone})
    end
  end

  # In the thread

  defp wait(runtime, group, delay) do
    timer = Process.send_after(self(), :resume_group, delay)
    %{runtime | group: %{group | task: nil, timer: timer}}
  end

  @doc "Ends the task of the group that goes on, which starts over with `resume/1`."
  @spec park(Runtime.t()) :: Runtime.t()
  def park(%Runtime{group: %__MODULE__{task: task, timer: timer} = group} = runtime) do
    if task, do: :ok = kill(task)
    if timer, do: Process.cancel_timer(timer)
    %{runtime | group: %{group | task: nil, timer: nil}}
  end

  def park(%Runtime{} = runtime), do: runtime

  defp kill(%Replay{} = replay), do: Replay.kill(replay)

  # It only runs code of the kernel. The callback it waits for is ended by its plugin.
  defp kill(%Task{} = task) do
    _too_late = Task.shutdown(task, :brutal_kill)
    :ok
  end

  @doc "Starts a group over that waits without a task, also before its time."
  @spec resume(Runtime.t()) :: Runtime.t()
  def resume(%Runtime{group: %__MODULE__{task: nil} = group} = runtime),
    do: group.again.(%{park(runtime) | group: nil})

  def resume(%Runtime{} = runtime), do: runtime

  @doc "Has whatever the group waits for tried again now."
  @spec retry_now(Runtime.t()) :: :ok
  def retry_now(%Runtime{group: %__MODULE__{task: nil}}) do
    send(self(), :resume_group)
    :ok
  end

  def retry_now(%Runtime{group: %__MODULE__{task: %Task{}}} = runtime) do
    line = Runtime.line(runtime)

    for plugin <- runtime.initial.config.plugins,
        do: :ok = Plugin.retry_now(Names.via({:plugin, line, PluginConfig.id(plugin)}))

    :ok
  end

  def retry_now(%Runtime{}), do: :ok

  @doc "Goes on with the group if the message is about it."
  @spec news(Runtime.t(), message :: term()) :: {:ok, Runtime.t()} | :none
  def news(%Runtime{group: %__MODULE__{task: %Replay{} = replay} = group} = runtime, message) do
    case Replay.news(replay, message) do
      {:done, draft} -> {:ok, caught_up(%{runtime | group: nil}, group, draft)}
      {:crash, crash} -> {:ok, broke(%{runtime | group: nil}, group, crash)}
      :ended -> {:ok, attempt(runtime, group)}
      {:goes_on, replay} -> {:ok, %{runtime | group: %{group | task: replay}}}
      :none -> :none
    end
  end

  def news(%Runtime{group: %__MODULE__{task: %Task{ref: ref}} = group} = runtime, {ref, result}) do
    Process.demonitor(ref, [:flush])

    case result do
      {:done, result} -> {:ok, finish(%{runtime | group: nil}, group, result)}
      :gone -> {:ok, wait(runtime, group, @soon)}
    end
  end

  def news(
        %Runtime{group: %__MODULE__{task: %Task{ref: ref}} = group} = runtime,
        {:DOWN, ref, :process, _pid, reason}
      ) do
    # Somebody ended it, most likely its supervisor, maybe before it was monitored. Anything
    # else is a mistake in the kernel.
    if reason in [:killed, :shutdown, :noproc],
      do: {:ok, wait(runtime, group, @soon)},
      else: exit({:shifu_kernel, reason})
  end

  def news(%Runtime{}, _message), do: :none

  defp broke(runtime, group, crash) do
    case Runtime.replay_broke(runtime, crash) do
      {:again, delay, runtime} -> wait(runtime, group, delay)
      {:over, runtime} -> crashed(runtime, group, crash, draft(runtime, group))
    end
  end

  @doc """
  Writes a stop, also while a group goes on, which starts over after that. If the stop
  can't be written now, the group waits until the Tape works.
  """
  @spec stop(Runtime.t(), Entry.t(), Runtime.from()) :: Runtime.t()
  def stop(%Runtime{group: nil} = runtime, entry, from),
    do: Runtime.stop(%{runtime | steps: 0}, entry, from)

  def stop(%Runtime{} = runtime, entry, from) do
    %{group: group} = runtime = park(runtime)

    runtime =
      %{runtime | group: nil}
      |> Runtime.stop(entry, from)
      |> Runtime.if_current(&CallFlow.end_stopped/1)

    if Runtime.current?(runtime),
      do: group.again.(runtime),
      else: %{runtime | group: group}
  end

  defp finish(runtime, %{once?: false} = group, {{:crash, crash}, draft}) do
    case Runtime.give_up(runtime, crash) do
      {:without, runtime} -> group.again.(runtime)
      {:failed, runtime} -> crashed(runtime, group, crash, draft)
    end
  end

  defp finish(runtime, group, {{:crash, crash}, draft}),
    do: crashed(runtime, group, crash, draft)

  defp finish(runtime, group, {answer, %Draft{entries: []} = draft}),
    do: group.then.({answer, draft, Runtime.keep(runtime, draft)})

  defp finish(runtime, group, {answer, draft}), do: group.then.({answer, draft, runtime})

  defp crashed(runtime, group, crash, draft),
    do: group.then.({{:crash, crash}, draft, Runtime.tell(runtime, draft)})
end
