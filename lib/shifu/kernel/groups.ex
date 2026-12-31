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
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.CallFlow
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.State

  typed_structor do
    @typedoc """
    A group that goes on.

      * `known` - what broke in it before
      * `again` - starts it over after a stop
    """

    field :task, EntryPipeline.t()
    field :job, job(), enforce: true
    field :known, EntryPipeline.known(), default: %{}
    field :then, then(), enforce: true
    field :again, (Runtime.t() -> Runtime.t()), enforce: true
  end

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
  def run(%Runtime{group: nil} = runtime, callbacks, job, then) do
    again = &run(&1, callbacks, job, then)

    if runtime.behind do
      {_seen, entries} = runtime.behind

      # Plugins may be behind once more after a stop, so this starts over then.
      go_on = fn
        {:caught_up, _draft, runtime} -> again.(runtime)
        stuck -> then.(stuck)
      end

      start(runtime, [:apply_entry], %__MODULE__{
        job: catch_up(entries),
        then: go_on,
        again: again
      })
    else
      start(runtime, callbacks, %__MODULE__{job: job, then: then, again: again})
    end
  end

  defp start(%{kernel: state} = runtime, callbacks, group) do
    if Enum.all?(callbacks, &(State.plugins(state, &1) == [])),
      do: finish(runtime, group, group.job.(draft(runtime))),
      else: attempt(runtime, group)
  end

  # Plugins catch up from the state they have last seen, not from the one of the kernel.
  defp draft(%{behind: {seen, _entries}}), do: draft_on(seen)
  defp draft(%{kernel: state}), do: draft_on(state)

  defp draft_on(state), do: Draft.new(state, Runtime.now(), &EntryPipeline.ask/4)

  defp catch_up(entries) do
    fn %{state: state} = draft ->
      case Draft.catch_up(draft, entries) do
        {:ok, draft} -> {:caught_up, %{draft | entries: []}}
        {:crash, crash, draft} -> {{:stuck, crash}, Draft.drop(draft, state)}
      end
    end
  end

  defp attempt(%{starting?: true} = runtime, group),
    do: %{runtime | group: %{group | task: nil}}

  # The task gets a copy of what its function refers to, so not the whole group.
  defp attempt(runtime, %{job: job} = group) do
    draft = draft(runtime)
    supervisor = Names.via({:entry_pipelines, Runtime.line(runtime)})
    watched = Map.keys(runtime.tries)
    task = EntryPipeline.start(supervisor, fn -> job.(draft) end, group.known, watched)
    %{runtime | group: %{group | task: task}}
  catch
    # The supervisor of the tasks isn't there.
    :exit, _reason ->
      Process.send_after(self(), :resume_group, 10)
      %{runtime | group: %{group | task: nil}}
  end

  @doc "Ends the task of the group that goes on, which starts over with `resume/1`."
  @spec park(Runtime.t()) :: Runtime.t()
  def park(%Runtime{group: %__MODULE__{task: task} = group} = runtime) when task != nil do
    :ok = EntryPipeline.kill(task)
    %{runtime | group: %{group | task: nil}}
  end

  def park(%Runtime{} = runtime), do: runtime

  @doc """
  Starts a group over that waits without a task. It comes to nothing if the Tape
  failed meanwhile.
  """
  @spec resume(Runtime.t()) :: Runtime.t()
  def resume(%Runtime{kernel: nil, group: %__MODULE__{task: nil} = group} = runtime),
    do: group.then.({:stuck, :rebuilding, %{runtime | group: nil}})

  def resume(%Runtime{group: %__MODULE__{task: nil, again: again}} = runtime),
    do: again.(%{runtime | group: nil})

  def resume(%Runtime{} = runtime), do: runtime

  @doc """
  Goes on with the group if the message is about it.

  A task that is ended before it gets to a plugin was ended with its supervisor, and
  the group starts over.
  """
  @spec news(Runtime.t(), message :: term()) :: {:ok, Runtime.t()} | :none
  def news(
        %Runtime{group: %__MODULE__{task: %{at: nil, task: %{ref: ref}}} = group} = runtime,
        {:DOWN, ref, :process, _pid, reason}
      )
      when reason in [:killed, :shutdown],
      do: {:ok, attempt(runtime, group)}

  def news(%Runtime{group: %__MODULE__{task: task} = group} = runtime, message)
      when task != nil do
    case EntryPipeline.news(group.task, message) do
      {:done, result, notices} ->
        {worked, notices} = Enum.split_with(notices, &match?({:worked, _key}, &1))
        runtime = Runtime.worked(%{runtime | group: nil}, worked(worked, result))
        {:ok, runtime |> tell(result, notices) |> finish(group, result)}

      {:crash, crash} ->
        known = Map.put(group.known, {crash.plugin, crash.callback, crash.about}, crash)
        {:ok, attempt(runtime, %{group | known: known})}

      {:goes_on, task} ->
        {:ok, %{runtime | group: %{group | task: task}}}

      :none ->
        :none
    end
  end

  # Not if it broke in the same group, on another entry of the kind.
  defp worked(notices, {_answer, draft}) do
    broke =
      for {:plugin_crashed, crash} <- draft.notices,
          do: {crash.plugin, crash.callback, crash.about}

    for({:worked, key} <- notices, do: key) -- broke
  end

  # These entries are old. What a plugin does with them has been told before.
  defp tell(runtime, {:caught_up, _draft}, _notices), do: runtime

  defp tell(runtime, _result, notices),
    do: Enum.reduce(notices, runtime, &Runtime.notify_once(&2, &1))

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

  defp finish(runtime, group, {{:stuck, crash}, draft}),
    do: group.then.({:stuck, crash, Runtime.stay_behind(runtime, draft)})

  defp finish(runtime, group, {answer, %Draft{entries: []} = draft}),
    do: group.then.({answer, draft, Runtime.keep(runtime, draft)})

  defp finish(runtime, group, {answer, draft}), do: group.then.({answer, draft, runtime})
end
