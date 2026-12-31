defmodule Shifu.Kernel.Groups do
  @moduledoc """
  Has groups of entries computed for the branch, one at a time, see `Shifu.Kernel.Group`.

  A group asks plugins, so it runs in a `Shifu.Kernel.EntryPipeline`. The branch doesn't
  wait inside a function: `run/4` leaves the group in the runtime, along with what to
  do `then`, and `news/2` goes on with that once the task is done. Until then the
  branch puts the other messages off, which keeps them in order, see
  `Shifu.Kernel.Branch` for what doesn't wait. A stop doesn't: it is written at once and the
  group starts over after it, with whatever it was about.

  A group that has no plugin to ask needs no process, and is over right away.

  A group that can't be asked about now waits without a task, and starts over from
  there: while the Session isn't ready, and while the supervisor of its tasks is
  being restarted.

  If a plugin takes the task down, the group also starts over, and that callback
  isn't asked about an entry of that kind again. So a hard crash ends up in the same
  place as an exception.

  Before a group, plugins catch up with what is on the Tape, see `Shifu.Kernel.Replay`.
  That goes on in the place of the group, which starts over from there. If a plugin breaks
  on it, all of it is tried again after a while, and the group waits.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.CallFlow
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Replay
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.State

  typed_structor do
    @typedoc """
    A group that goes on.

      * `task` - what asks the plugins, `nil` while the group waits
      * `timer` - until it starts over by itself
      * `job` - `:replay` while plugins catch up
      * `known` - what broke in it before
      * `again` - starts it over
    """

    field :task, EntryPipeline.t() | Replay.t()
    field :timer, reference()
    field :job, job() | :replay, enforce: true
    field :known, EntryPipeline.known(), default: %{}
    field :then, then(), enforce: true
    field :again, (Runtime.t() -> Runtime.t()), enforce: true
  end

  # In milliseconds, until a task is started again for which there was no supervisor.
  @soon 10

  @typedoc "What a group is about. It gets an empty draft once plugins have caught up."
  @type job :: (Draft.t() -> {answer :: term(), Draft.t()})

  @typedoc """
  What to do after a group.

  If its draft has no entries, the runtime has taken over its state already.
  Otherwise this has to write it. `:stuck` means that nothing came of the group,
  because the Tape failed meanwhile or a plugin can't catch up with it.
  """
  @type then :: (result() -> Runtime.t())
  @type result ::
          {answer :: term(), Draft.t(), Runtime.t()} | {:stuck, reason :: term(), Runtime.t()}

  @doc """
  Runs a group, and `then` what comes after it.

  `callbacks` are those a group of this kind starts with. If no plugin has one of
  them, it asks nobody.
  """
  @spec run(Runtime.t(), [atom()], job(), then()) :: Runtime.t()
  def run(%Runtime{group: nil, behind: nil} = runtime, callbacks, job, then) do
    group = %__MODULE__{job: job, then: then, again: &run(&1, callbacks, job, then)}

    if Enum.all?(callbacks, &(State.plugins(runtime.kernel, &1) == [])),
      do: finish(runtime, group, job.(draft(runtime))),
      else: attempt(runtime, group)
  end

  def run(%Runtime{group: nil, behind: {seen, steps}} = runtime, callbacks, job, then) do
    group = %__MODULE__{job: :replay, then: then, again: &run(&1, callbacks, job, then)}

    if State.plugins(runtime.kernel, :apply_entry) == [],
      do: caught_up(runtime, group, Replay.without_plugins(seen, steps)),
      else: attempt(runtime, group)
  end

  defp caught_up(runtime, group, draft), do: group.again.(Runtime.keep(runtime, draft))

  defp draft(%{kernel: state}), do: Draft.new(state, Runtime.now(), &EntryPipeline.ask/4)

  defp attempt(%{starting?: true} = runtime, group),
    do: %{runtime | group: %{group | task: nil}}

  defp attempt(runtime, group) do
    %{runtime | group: %{group | task: start(runtime, group.job, group.known)}}
  catch
    # The supervisor of the tasks isn't there.
    :exit, _reason -> wait(runtime, group, @soon)
  end

  defp start(%{behind: {seen, steps}} = runtime, :replay, _known),
    do: Replay.start(Names.via({:workers, Runtime.line(runtime)}), seen, steps)

  # The task gets a copy of what its function refers to, so not the whole group.
  defp start(runtime, job, known) do
    draft = draft(runtime)
    supervisor = Names.via({:entry_pipelines, Runtime.line(runtime)})
    EntryPipeline.start(supervisor, fn -> job.(draft) end, known, Map.keys(runtime.tries))
  end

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
  defp kill(%EntryPipeline{} = task), do: EntryPipeline.kill(task)

  @doc """
  Starts a group over that waits without a task, also before its time. It comes to nothing
  if the Tape failed meanwhile.
  """
  @spec resume(Runtime.t()) :: Runtime.t()
  def resume(%Runtime{group: %__MODULE__{task: nil} = group} = runtime) do
    runtime = %{park(runtime) | group: nil}

    if runtime.kernel,
      do: group.again.(runtime),
      else: group.then.({:stuck, :rebuilding, runtime})
  end

  def resume(%Runtime{} = runtime), do: runtime

  @doc """
  Goes on with the group if the message is about it.

  A task that is ended before it gets to a plugin was ended with its supervisor, and
  the group starts over.
  """
  @spec news(Runtime.t(), message :: term()) :: {:ok, Runtime.t()} | :none
  def news(
        %Runtime{group: %__MODULE__{task: %EntryPipeline{at: nil, task: %{ref: ref}}} = group} =
          runtime,
        {:DOWN, ref, :process, _pid, reason}
      )
      when reason in [:killed, :shutdown],
      do: {:ok, attempt(runtime, group)}

  def news(%Runtime{group: %__MODULE__{task: %Replay{} = replay} = group} = runtime, message) do
    case Replay.news(replay, message) do
      {:done, draft} -> {:ok, caught_up(%{runtime | group: nil}, group, draft)}
      {:crash, crash} -> {:ok, broke(%{runtime | group: nil}, group, crash)}
      :ended -> {:ok, attempt(runtime, group)}
      {:goes_on, replay} -> {:ok, %{runtime | group: %{group | task: replay}}}
      :none -> :none
    end
  end

  def news(%Runtime{group: %__MODULE__{task: task} = group} = runtime, message)
      when task != nil do
    case EntryPipeline.news(group.task, message) do
      {:done, result, notices} ->
        {worked, notices} = Enum.split_with(notices, &match?({:worked, _key}, &1))
        runtime = Runtime.worked(%{runtime | group: nil}, worked(worked, result))
        runtime = Enum.reduce(notices, runtime, &Runtime.notify_once(&2, &1))
        {:ok, finish(runtime, group, result)}

      {:crash, crash} ->
        known = Map.put(group.known, {crash.plugin, crash.callback, crash.about}, crash)
        {:ok, attempt(runtime, %{group | known: known})}

      {:goes_on, task} ->
        {:ok, %{runtime | group: %{group | task: task}}}

      :none ->
        :none
    end
  end

  def news(%Runtime{}, _message), do: :none

  defp broke(runtime, group, crash) do
    case Runtime.replay_broke(runtime, crash) do
      {:again, delay, runtime} -> wait(runtime, group, delay)
      {:over, runtime} -> group.then.({:stuck, crash, runtime})
    end
  end

  # Not if it broke in the same group, on another entry of the kind.
  defp worked(notices, {_answer, draft}) do
    broke =
      for {:plugin_crashed, crash} <- draft.notices,
          do: {crash.plugin, crash.callback, crash.about}

    for({:worked, key} <- notices, do: key) -- broke
  end

  @doc "Stops while a group goes on. Whoever asked for that gets the answer from here."
  @spec stop(Runtime.t(), Entry.t(), Runtime.from()) :: Runtime.t()
  def stop(%Runtime{group: %__MODULE__{} = group} = runtime, entry, from) do
    go_on = fn
      %{kernel: nil} = runtime -> group.then.({:stuck, :rebuilding, runtime})
      runtime -> group.again.(runtime)
    end

    Runtime.stop(%{park(runtime) | group: nil}, entry, from, fn
      %{kernel: nil} = runtime -> go_on.(runtime)
      runtime -> CallFlow.end_stopped(runtime, go_on)
    end)
  end

  defp finish(runtime, group, {answer, %Draft{entries: []} = draft}),
    do: group.then.({answer, draft, Runtime.keep(runtime, draft)})

  defp finish(runtime, group, {answer, draft}), do: group.then.({answer, draft, runtime})
end
