defmodule Shifu.Kernel.Replay do
  @moduledoc """
  Has the plugins of a line apply what is on its Tape already, all of it in one `Task`.

  That is after a start, after a rewind or another list of plugins, and for what the kernel
  has written without asking them. None of it can be refused any more, and there may be a
  lot of it, so it doesn't go through the process of each plugin.

  Before each callback the task says whose is next. So there is always one to blame if it
  hangs or takes the task down, and its time limit starts. The process that starts a replay
  has to be a `GenServer`. It goes on with its messages, and shows them to `news/2`.

  Nobody hears of what callbacks do that they shouldn't: these entries are old, and it has
  been told before.
  """

  use TypedStructor

  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.State
  alias Shifu.PluginCrash

  typed_structor do
    @typedoc """
      * `id` - what the task says comes with it
      * `at` - the callback that runs now, as the crash it would be, without the reason
      * `timer` - until that has taken too long
    """

    field :task, Task.t(), enforce: true
    field :id, reference(), enforce: true
    field :at, PluginCrash.t()
    field :timer, reference()
  end

  @typedoc """
    * `{:done, draft}` - the state after it, and the calls that are open then. The draft has
      no entries: they are written.
    * `{:crash, crash}` - a plugin broke, and nothing came of it
    * `:ended` - the supervisor of the tasks took it down, and no plugin is to blame
    * `{:goes_on, replay}` - it got to another callback
    * `:none` - the message is about something else
  """
  @type news ::
          {:done, Draft.t()} | {:crash, PluginCrash.t()} | :ended | {:goes_on, t()} | :none

  @doc "Starts it under a `Task.Supervisor`, from the state that plugins have seen."
  @spec start(Supervisor.supervisor(), State.t(), [State.step()]) :: t()
  def start(supervisor, %State{} = seen, steps) do
    owner = self()
    id = make_ref()
    says = &GenServer.cast(owner, {__MODULE__, id, &1})

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        {result, _notices} = Callback.inside(fn -> apply_all(seen, steps, says) end)
        result
      end)

    %__MODULE__{task: task, id: id}
  end

  @doc "Does it right here. That is only for a line on which no plugin applies entries."
  @spec without_plugins(State.t(), [State.step()]) :: Draft.t()
  def without_plugins(%State{} = seen, steps) do
    {:done, draft} = apply_all(seen, steps, fn _nobody -> :ok end)
    draft
  end

  @doc "What a message says about it. Those of replays before it say nothing."
  @spec news(t(), message :: term()) :: news()
  def news(%__MODULE__{task: %Task{ref: ref}} = replay, {ref, result}) do
    Process.demonitor(ref, [:flush])
    stop_timer(replay)
    result
  end

  def news(%__MODULE__{task: %Task{ref: ref}} = replay, {:DOWN, ref, :process, _pid, reason}) do
    stop_timer(replay)
    down(replay.at, reason)
  end

  def news(%__MODULE__{id: id} = replay, {__MODULE__, id, {at, timeout}}) do
    stop_timer(replay)
    {:goes_on, %{replay | at: at, timer: start_timer(timeout)}}
  end

  def news(%__MODULE__{timer: timer} = replay, {:timeout, timer, __MODULE__}) do
    :ok = kill(replay)
    {:crash, %{replay.at | reason: :timeout}}
  end

  def news(%__MODULE__{}, _message), do: :none

  @doc "Ends it. Nothing it did counts."
  @spec kill(t()) :: :ok
  def kill(%__MODULE__{task: task} = replay) do
    stop_timer(replay)
    _too_late = Task.shutdown(task, :brutal_kill)
    :ok
  end

  # An exit of the callback itself is caught, so this comes from the supervisor.
  # `:noproc` is the same as `:killed`: the task was gone before it was monitored.
  defp down(_at, :shutdown), do: :ended
  defp down(nil, reason) when reason in [:killed, :noproc], do: :ended
  # Without a plugin to blame it is a mistake in the kernel.
  defp down(nil, reason), do: exit({:shifu_kernel, reason})
  defp down(at, reason), do: {:crash, %{at | reason: {:exit, Crash.without_args(reason)}}}

  defp start_timer(:infinity), do: nil
  defp start_timer(timeout), do: :erlang.start_timer(timeout, self(), __MODULE__)

  defp stop_timer(%{timer: nil}), do: :ok
  defp stop_timer(%{timer: timer}), do: Process.cancel_timer(timer)

  # In the task

  defp apply_all(seen, steps, says) do
    ask = fn plugin, callback, args, check ->
      :ok = says.({Callback.blame(plugin, callback, args), plugin.timeout})
      Callback.call(plugin, callback, args, check)
    end

    case seen |> Draft.new(DateTime.utc_now(), ask) |> Draft.catch_up(steps) do
      {:ok, draft} -> {:done, %{draft | entries: [], notices: []}}
      {:crash, crash} -> {:crash, crash}
    end
  end
end
