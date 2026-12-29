defmodule Shifu.Kernel.EntryPipeline do
  @moduledoc """
  Runs code of plugins in a `Task`.

  Plugins may crash, hang or be killed. None of that reaches the process that
  started the task, which learns what broke instead. Before each callback the task
  says which plugin comes next, so there is always one to blame, and the time limit
  of that plugin starts.

  The process that starts one with `start/3` has to be a `GenServer`. It goes on
  with its messages, and shows them to `news/2`.
  """

  use TypedStructor

  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Plugin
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

  @typedoc "A callback of a plugin, and the kind of entry it is asked about."
  @type key :: {Plugin.id(), atom(), PluginCrash.about()}

  @typedoc "What broke in a task before this one. It is not called again."
  @type known :: %{optional(key()) => PluginCrash.t()}

  @typedoc """
    * `{:done, result, notices}` - what the function returned, and what to tell
    * `{:crash, crash}` - a plugin took the task down, or too long
    * `{:goes_on, task}` - it got to another callback
    * `:none` - the message is about something else
  """
  @type news ::
          {:done, term(), [term()]} | {:crash, PluginCrash.t()} | {:goes_on, t()} | :none

  @doc """
  Runs the function under a `Task.Supervisor`.

  For each of `watched` that worked there is a notice `{:worked, key}`.
  """
  @spec start(Supervisor.supervisor(), (-> term()), known(), [key()]) :: t()
  def start(supervisor, fun, known, watched \\ []) do
    owner = self()
    id = make_ref()
    says = &GenServer.cast(owner, {__MODULE__, id, &1})
    task = Task.Supervisor.async_nolink(supervisor, fn -> inside(fun, known, watched, says) end)
    %__MODULE__{task: task, id: id}
  end

  defp inside(fun, known, watched, says) do
    Process.put(__MODULE__, %{
      known: known,
      watched: watched,
      says: says,
      about: nil,
      notices: []
    })

    result = fun.()
    {result, Enum.reverse(Process.get(__MODULE__).notices)}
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

  @doc """
  Says that a callback of a plugin runs next, and what it is asked about.

  Outside of a task there is nobody to tell.
  """
  @spec enter(PluginConfig.t(), atom(), PluginCrash.about()) :: :ok | {:crash, PluginCrash.t()}
  def enter(plugin, callback, about) do
    key = {PluginConfig.id(plugin), callback, about}

    case Process.get(__MODULE__) do
      nil ->
        :ok

      %{known: %{^key => crash}} ->
        {:crash, crash}

      %{says: says} = inside ->
        Process.put(__MODULE__, %{inside | about: about})
        says.({%{plugin | opts: []}, callback, about})
    end
  end

  @doc "What the callback that ran last was asked about."
  @spec about() :: PluginCrash.about()
  def about, do: with(%{about: about} <- Process.get(__MODULE__), do: about)

  @doc "Takes note that a callback worked, if somebody waits for that."
  @spec worked(PluginConfig.t(), atom(), PluginCrash.about()) :: :ok
  def worked(plugin, callback, about) do
    key = {PluginConfig.id(plugin), callback, about}

    with %{watched: watched} <- Process.get(__MODULE__),
         true <- key in watched,
         do: tell({:worked, key})

    :ok
  end

  @doc "Has whoever started the task learn of something. Outside of one nobody does."
  @spec tell(term()) :: :ok
  def tell(notice) do
    with %{notices: notices} = inside <- Process.get(__MODULE__),
         do: Process.put(__MODULE__, %{inside | notices: [notice | notices]})

    :ok
  end

  @doc "Whether this process is such a task, so the Session waits for it."
  @spec inside?() :: boolean()
  def inside?, do: Process.get(__MODULE__) != nil
end
