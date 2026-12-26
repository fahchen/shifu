defmodule Shifu.Kernel.Rounds do
  @moduledoc """
  Runs rounds for the agent, one at a time.

  A round asks plugins, so it runs in a `Shifu.Kernel.PluginTask`. The agent waits
  for it, and other messages wait for the agent, which keeps them in order. Two
  things don't wait: a question for the status, and a stop. A stop is written at
  once and the round starts over after it, with whatever it was about.

  A round that has no plugin to ask needs no process, and runs in the agent.

  If a plugin takes the task down, the round also starts over, and that callback
  isn't called again. So a hard crash ends up in the same place as an exception.
  """

  alias Shifu.Kernel.CallFlow
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginTask
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Status

  @typedoc "What a round is about. It gets the state once plugins have caught up."
  @type job :: (State.t(), DateTime.t() -> {answer :: term(), Draft.t()})

  @doc """
  Runs a round.

  `callbacks` are those a round of this kind starts with. If no plugin has one of
  them, it asks nobody.

  If its draft has no entries, the runtime has taken over its state already.
  Otherwise the caller writes it. `:stuck` means that nothing came of the round,
  because the Tape failed meanwhile or a plugin can't catch up with it.
  """
  @spec run(Runtime.t(), [atom()], job()) ::
          {term(), Draft.t(), Runtime.t()} | {:stuck, reason :: term(), Runtime.t()}
  def run(%Runtime{} = runtime, callbacks, job) do
    # Plugins may be behind once more after a stop, so this starts over then.
    first =
      if runtime.behind,
        do: start(runtime, [:apply_entry], catch_up(runtime.behind)),
        else: start(runtime, callbacks, job)

    case first do
      {:caught_up, _draft, runtime} -> run(runtime, callbacks, job)
      {:stopped, %{kernel: nil} = runtime} -> {:stuck, :rebuilding, runtime}
      {:stopped, runtime} -> run(runtime, callbacks, job)
      result -> result
    end
  end

  defp start(%{kernel: state} = runtime, callbacks, job) do
    if Enum.all?(callbacks, &(State.plugins(state, &1) == [])),
      do: finish(runtime, job.(state, Runtime.now())),
      else: attempt(runtime, job, %{})
  end

  defp catch_up({state, entries}) do
    fn _state, at ->
      case state |> Draft.new(at) |> Draft.catch_up(entries) do
        {:ok, draft} -> {:caught_up, %{draft | entries: [], requests: %{}}}
        {:crash, crash, draft} -> {{:stuck, crash}, Draft.drop(draft, state)}
      end
    end
  end

  defp attempt(%{kernel: state} = runtime, job, known) do
    now = Runtime.now()
    workers = Names.via({:workers, Runtime.session_id(runtime)})
    await(runtime, job, known, PluginTask.start(fn -> job.(state, now) end, known, workers))
  end

  defp await(runtime, job, known, task) do
    case PluginTask.await(task, [:calls]) do
      # These entries are old. What a plugin does with them has been told before.
      {{:done, {:caught_up, _draft} = result}, _task} ->
        finish(runtime, result)

      {{:done, result}, task} ->
        task.notices
        |> Enum.reverse()
        |> Enum.reduce(runtime, &Runtime.notify_once(&2, &1))
        |> finish(result)

      {{:crash, crash}, _task} ->
        attempt(runtime, job, Map.put(known, {crash.plugin, crash.callback}, crash))

      {{:asked, from, :status}, task} ->
        GenServer.reply(from, Status.of(runtime))
        await(runtime, job, known, task)

      {{:asked, from, {:stop, entry}}, task} ->
        PluginTask.kill(task)
        {reply, runtime} = Runtime.stop(runtime, entry)
        GenServer.reply(from, reply)
        {:stopped, if(runtime.kernel, do: CallFlow.end_stopped(runtime), else: runtime)}
    end
  end

  defp finish(runtime, {{:stuck, crash}, draft}),
    do: {:stuck, crash, Runtime.stay_behind(runtime, draft)}

  defp finish(runtime, {answer, %Draft{entries: []} = draft}),
    do: {answer, draft, Runtime.keep(runtime, draft)}

  defp finish(runtime, {answer, draft}), do: {answer, draft, runtime}
end
