defmodule Shifu.Kernel.Rounds do
  @moduledoc """
  Runs rounds for the agent, one at a time.

  A round asks plugins, so it runs in a `Shifu.Kernel.PluginTask`. The agent waits
  for it, and other messages wait for the agent, which keeps them in order. Two
  things don't wait: a question for the status, and a stop. A stop is written at
  once and the round starts over after it, with whatever it was about.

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

  If its draft has no entries, the runtime has taken over its state already.
  Otherwise the caller writes it. `:stuck` means that nothing came of the round,
  because the Tape failed meanwhile or a plugin can't catch up with it.
  """
  @spec run(Runtime.t(), job()) ::
          {term(), Draft.t(), Runtime.t()} | {:stuck, reason :: term(), Runtime.t()}
  def run(%Runtime{} = runtime, job) do
    # Plugins may be behind once more after a stop, so this starts over then.
    case attempt(runtime, if(runtime.behind, do: catch_up(runtime.behind), else: job), %{}) do
      {:caught_up, _draft, runtime} -> run(runtime, job)
      {:stopped, %{kernel: nil} = runtime} -> {:stuck, :rebuilding, runtime}
      {:stopped, runtime} -> run(runtime, job)
      result -> result
    end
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
      {{:done, {{:stuck, crash}, draft}}, _task} ->
        {:stuck, crash, Runtime.stay_behind(runtime, draft)}

      {{:done, {answer, %Draft{entries: []} = draft}}, _task} ->
        {answer, draft, Runtime.keep(runtime, draft)}

      {{:done, {answer, draft}}, _task} ->
        {answer, draft, runtime}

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
end
