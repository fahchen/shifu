defmodule Shifu.Kernel.PluginTask do
  @moduledoc """
  A process that runs code of plugins.

  Plugins may crash, hang or be killed. None of that reaches the process that
  waits here, which learns what broke instead. Before each callback the task says
  which plugin comes next, so there is always one to blame, and the time limit of
  that plugin starts.

  Results that come after the task was given up are dropped.
  """

  alias Shifu.Kernel.PluginConfig
  alias Shifu.PluginCrash

  @enforce_keys [:pid, :ref]
  defstruct [:pid, :ref, :at, deadline: :infinity]

  @type t :: %__MODULE__{
          pid: pid(),
          ref: reference(),
          at: {PluginConfig.t(), atom()} | nil,
          deadline: integer() | :infinity
        }

  @typedoc "Callbacks that broke in a task before this one. They are not called again."
  @type known :: %{optional({module(), atom()}) => PluginCrash.t()}

  @typedoc """
    * `{:done, result}` - what the function returned
    * `{:crash, crash}` - a plugin took the task down, or too long
    * `{:asked, from, request}` - another process called in between, and must not
      wait
  """
  @type event ::
          {:done, term()} | {:crash, PluginCrash.t()} | {:asked, GenServer.from(), term()}

  @doc """
  Runs the function in a process of its own.

  With a supervisor it is one of its children, otherwise nobody else looks after
  it.
  """
  @spec start((-> term()), known(), Supervisor.supervisor() | nil) :: t()
  def start(fun, known \\ %{}, supervisor \\ nil) do
    pid = start_process(supervisor)
    ref = Process.monitor(pid, alias: :demonitor)
    # Not as an argument of the process, or the supervisor would get a copy.
    send(pid, {__MODULE__, ref, fun, known})
    %__MODULE__{pid: pid, ref: ref}
  end

  defp start_process(nil), do: :proc_lib.spawn(__MODULE__, :init, [])

  defp start_process(supervisor) do
    child = %{id: __MODULE__, start: {__MODULE__, :start_link, []}, restart: :temporary}
    {:ok, pid} = DynamicSupervisor.start_child(supervisor, child)
    pid
  end

  @doc false
  @spec start_link() :: {:ok, pid()}
  def start_link, do: {:ok, :proc_lib.spawn_link(__MODULE__, :init, [])}

  @doc false
  @spec init() :: term()
  def init do
    receive do
      {__MODULE__, ref, fun, known} ->
        Process.put(__MODULE__, {ref, known})
        send(ref, {ref, :done, fun.()})
    end
  end

  @doc """
  Waits for the task.

  With `:calls`, a call of this process as a `GenServer` that has to be answered
  meanwhile interrupts the wait: a stop, or a question for the status.
  """
  @spec await(t(), [:calls]) :: {event(), t()}
  def await(%__MODULE__{ref: ref} = task, opts \\ []) do
    calls? = :calls in opts

    receive do
      {^ref, :at, plugin, callback} ->
        await(%{task | at: {plugin, callback}, deadline: deadline(plugin.timeout)}, opts)

      {^ref, :kernel} ->
        await(%{task | at: nil, deadline: :infinity}, opts)

      {^ref, :done, result} ->
        Process.demonitor(ref, [:flush])
        {{:done, result}, task}

      {:DOWN, ^ref, :process, _pid, reason} ->
        {{:crash, crash(task, {:exit, reason})}, task}

      {:"$gen_call", from, {:stop, _entry} = request} when calls? ->
        {{:asked, from, request}, task}

      {:"$gen_call", from, :status} when calls? ->
        {{:asked, from, :status}, task}
    after
      left(task.deadline) ->
        kill(task)
        {{:crash, crash(task, :timeout)}, task}
    end
  end

  @doc "Ends the task. Nothing it did counts."
  @spec kill(t()) :: :ok
  def kill(%__MODULE__{pid: pid, ref: ref}) do
    Process.exit(pid, :kill)
    Process.demonitor(ref, [:flush])
    flush(ref)
  end

  defp flush(ref) do
    receive do
      {^ref, _news} -> flush(ref)
      {^ref, _news, _more} -> flush(ref)
      {^ref, _news, _more, _still_more} -> flush(ref)
    after
      0 -> :ok
    end
  end

  # Without a plugin to blame it is a mistake in the kernel.
  defp crash(%{at: nil}, reason), do: exit({:shifu_kernel, reason})

  defp crash(%{at: {plugin, callback}}, reason),
    do: %PluginCrash{plugin: plugin.module, callback: callback, reason: reason}

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp left(:infinity), do: :infinity
  defp left(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  @doc """
  Says that a callback of a plugin runs next.

  Outside of a task there is nobody to tell.
  """
  @spec enter(PluginConfig.t(), atom()) :: :ok | {:crash, PluginCrash.t()}
  def enter(plugin, callback) do
    case Process.get(__MODULE__) do
      nil ->
        :ok

      {_ref, known} when is_map_key(known, {plugin.module, callback}) ->
        {:crash, Map.fetch!(known, {plugin.module, callback})}

      {ref, _known} ->
        send(ref, {ref, :at, %{plugin | opts: []}, callback})
        :ok
    end
  end

  @doc "Says that the kernel does something that may take longer, like reading the Tape."
  @spec leave() :: :ok
  def leave do
    with {ref, _known} <- Process.get(__MODULE__), do: send(ref, {ref, :kernel})
    :ok
  end

  @doc "Whether this process is such a task, so the Session waits for it."
  @spec inside?() :: boolean()
  def inside?, do: Process.get(__MODULE__) != nil
end
