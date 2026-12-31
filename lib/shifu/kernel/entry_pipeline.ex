defmodule Shifu.Kernel.EntryPipeline do
  @moduledoc """
  Runs `init` of a plugin in a `Task`.

  Plugins may crash, hang or be killed. None of that reaches the process that
  started the task, which learns what broke instead. Before each callback the task
  says which plugin comes next, so there is always one to blame, and the time limit
  of that plugin starts.

  The process that starts one with `start/3` has to be a `GenServer`. It goes on
  with its messages, and shows them to `news/2`.
  """

  use TypedStructor

  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.PluginConfig
  alias Shifu.PluginCrash

  typed_structor do
    @typedoc """
      * `id` - what the task says comes with it
      * `at` - the callback that runs now
      * `timer` - until that has taken too long
    """

    field :task, Task.t(), enforce: true
    field :id, reference(), enforce: true
    field :at, {PluginConfig.t(), atom(), PluginCrash.about()}
    field :timer, reference()
  end

  @typedoc """
    * `{:done, result, notices}` - what the function returned, and what to tell
    * `{:crash, crash}` - a plugin took the task down, or too long
    * `{:goes_on, task}` - it got to another callback
    * `:none` - the message is about something else
  """
  @type news ::
          {:done, term(), [term()]} | {:crash, PluginCrash.t()} | {:goes_on, t()} | :none

  @doc "Runs the function under a `Task.Supervisor`."
  @spec start(Supervisor.supervisor(), (-> term())) :: t()
  def start(supervisor, fun) do
    owner = self()
    id = make_ref()
    says = &GenServer.cast(owner, {__MODULE__, id, &1})
    task = Task.Supervisor.async_nolink(supervisor, fn -> inside(fun, says) end)
    %__MODULE__{task: task, id: id}
  end

  defp inside(fun, says) do
    Process.put(__MODULE__, says)
    Callback.inside(fun)
  end

  @doc "What a message says about the task. Those of tasks before it say nothing."
  @spec news(t(), message :: term()) :: news()
  def news(%__MODULE__{task: %Task{ref: ref}} = task, {ref, {result, notices}}) do
    Process.demonitor(ref, [:flush])
    stop_timer(task)
    {:done, result, notices}
  end

  def news(%__MODULE__{task: %Task{ref: ref}} = task, {:DOWN, ref, :process, _pid, reason}) do
    stop_timer(task)
    {:crash, crash(task, {:exit, Crash.without_args(reason)})}
  end

  def news(%__MODULE__{id: id} = task, {__MODULE__, id, {plugin, _callback, _about} = at}) do
    stop_timer(task)
    {:goes_on, %{task | at: at, timer: start_timer(plugin.timeout)}}
  end

  def news(%__MODULE__{timer: timer} = task, {:timeout, timer, __MODULE__}) do
    :ok = kill(task)
    {:crash, crash(task, :timeout)}
  end

  def news(%__MODULE__{}, _message), do: :none

  @doc "Ends the task. Nothing it did counts."
  @spec kill(t()) :: :ok
  def kill(%__MODULE__{task: task} = pipeline) do
    stop_timer(pipeline)
    _too_late = Task.shutdown(task, :brutal_kill)
    :ok
  end

  defp start_timer(:infinity), do: nil
  defp start_timer(timeout), do: :erlang.start_timer(timeout, self(), __MODULE__)

  defp stop_timer(%{timer: nil}), do: :ok
  defp stop_timer(%{timer: timer}), do: Process.cancel_timer(timer)

  # Without a plugin to blame it is a mistake in the kernel.
  defp crash(%{at: nil}, reason), do: exit({:shifu_kernel, reason})

  defp crash(%{at: {plugin, callback, about}}, reason) do
    id = PluginConfig.id(plugin)
    %PluginCrash{plugin: id, callback: callback, about: about, reason: reason}
  end

  @doc "Ends the tasks under a supervisor whose owner is gone."
  @spec end_orphans(Supervisor.supervisor()) :: :ok
  def end_orphans(supervisor), do: end_orphans_of(Task.Supervisor.children(supervisor))

  # A task says who owns it only once it has the function to run, which its owner
  # may have sent and died right after. So look again at one that doesn't say yet.
  # It won't stay like that: without the function it ends by itself.
  defp end_orphans_of(pids) do
    case Enum.filter(pids, &silent?/1) do
      [] ->
        :ok

      silent ->
        Process.sleep(1)
        end_orphans_of(silent)
    end
  end

  # Whether it has yet to say who owns it. It is killed if it says and that is gone.
  defp silent?(pid) do
    with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
         {:"$callers", [owner | _callers]} <- List.keyfind(dictionary, :"$callers", 0) do
      unless Process.alive?(owner), do: Process.exit(pid, :kill)
      false
    else
      # It is gone, or has no `$callers` yet.
      nil -> Process.alive?(pid)
    end
  end

  # In the task

  @doc "Asks a plugin, see `Shifu.Kernel.Callback.call/4`, and says first that it does."
  @spec ask(PluginConfig.t(), atom(), [term()], Callback.check()) ::
          {:ok, term()} | {:crash, PluginCrash.t()}
  def ask(plugin, callback, args, check) do
    :ok = enter(plugin, callback, Callback.about(args))
    Callback.call(plugin, callback, args, check)
  end

  @doc "Says that a callback of a plugin runs next, and what it is asked about."
  @spec enter(PluginConfig.t(), atom(), PluginCrash.about()) :: :ok
  def enter(plugin, callback, about),
    do: Process.get(__MODULE__).({%{plugin | opts: []}, callback, about})
end
