defmodule Shifu.Kernel.SessionSupervisor do
  @moduledoc """
  The processes of one line of a Session, the main one or a fork.

      SessionSupervisor        rest_for_one
      ├─ Thread                coordinates the line, and is what the application talks to
      ├─ Plugins               one Plugin for each, and the processes they bring along
      ├─ Workers               a task for each try of a call or a callback, and one for the group
      │                        of entries that is computed, or the replay of the Tape
      └─ Forks                 one SessionSupervisor per fork of this line

  The one of the main line is what `Shifu.Sessions` holds. `Plugins` has only those
  processes that plugins bring along which the line doesn't share with the one it was
  opened from.

  They start in that order and end in the reverse one. If one breaks, those after it are
  ended and all of them start again. So without the thread nothing goes on, and the next one
  computes the line from the Tape: forks that were at work are started again, and of a call
  that ran nobody knows what it did, unless its tool has it run again. If that happens more
  than 10 times in 5 seconds, or more than twice `:max_run_restarts` if that is more, the line
  is given up, and the Session with it if that is the main one.

  When this supervisor closes, it doesn't answer, which tells the thread so.

  Killed, it leaves its children ending what they hold, under the names the next ones
  take. So whoever starts the Session again waits until they are gone, and no other Session
  waits for that. The next supervisor looks once more before it starts any. One that takes
  longer than `:leftover_timeout` is killed.

  All of them start at once. What takes a while, asking plugins above all, comes
  after that. So nobody who starts another Session waits for it, only who started
  this one.
  """

  use Supervisor, restart: :temporary

  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Options
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Plugins
  alias Shifu.Kernel.Thread
  alias Shifu.Kernel.Waiter
  alias Shifu.Tape

  @defaults [
    snapshot_every: 100,
    max_proposals: 100,
    max_run_restarts: 5,
    plugin_restart_delay: 1_000,
    leftover_timeout: 5_000
  ]
  @required [:id, :tape]
  # Without a default, because it matters whether they are given.
  @list [:plugins, :tools, :forks]

  # In milliseconds. What a Session has handled stays in the memory of a process until
  # that collects its garbage, which one without messages never does.
  @hibernate_after 15_000

  @typep prepared :: {:prepared, PluginList.given() | nil, keyword()}

  @doc """
  Checks the options, as far as that can be done without asking a plugin.
  """
  @spec prepare(keyword()) :: {:ok, prepared()} | {:error, term()}
  def prepare(opts) do
    opts = Options.validate!(opts, @required ++ @list ++ @defaults)
    _id = Options.fetch!(opts, :id)
    _tape = Options.fetch!(opts, :tape)

    with :ok <- max_proposals(opts[:max_proposals]),
         :ok <- max_run_restarts(opts[:max_run_restarts]),
         :ok <- plugin_restart_delay(opts[:plugin_restart_delay]),
         :ok <- leftover_timeout(opts[:leftover_timeout]),
         {:ok, given} <- PluginList.given(opts),
         do: {:ok, {:prepared, given, Keyword.drop(opts, @list)}}
  end

  defp max_proposals(max) when max == :infinity or (is_integer(max) and max > 0), do: :ok
  defp max_proposals(_other), do: {:error, {:invalid_option, :max_proposals}}

  defp max_run_restarts(max) when is_integer(max) and max >= 0, do: :ok
  defp max_run_restarts(_other), do: {:error, {:invalid_option, :max_run_restarts}}

  defp plugin_restart_delay(delay) when is_integer(delay) and delay >= 0, do: :ok

  defp plugin_restart_delay(_other), do: {:error, {:invalid_option, :plugin_restart_delay}}

  defp leftover_timeout(timeout) when is_integer(timeout) and timeout >= 0, do: :ok
  defp leftover_timeout(_other), do: {:error, {:invalid_option, :leftover_timeout}}

  @doc """
  Starts a Session under `Shifu.Sessions`, and waits until its plugins have said what
  they bring. See `Shifu.start_session/1`.
  """
  @spec start(prepared()) :: {:ok, pid()} | {:error, term()}
  def start(prepared),
    do: start(prepared, &DynamicSupervisor.start_child(Shifu.Sessions, {__MODULE__, &1}))

  # Waits for what a killed Session of the same ID left, for one that is closing, and then for
  # init.
  defp start({:prepared, given, opts} = prepared, start_tree) do
    :ok = left_gone(opts[:id], opts[:leftover_timeout])
    {:ok, waiter} = Waiter.start()

    case start_tree.({:prepared, given, Keyword.put(opts, :waiter, waiter)}) do
      {:ok, pid} ->
        Waiter.await(waiter, pid)

      {:error, reason} = error ->
        :ok = Waiter.stop(waiter)

        with {:already_started, pid} <- reason,
             false <- running?(pid),
             do: start(prepared, start_tree),
             else: (_final -> error)
    end
  end

  # Looked up before it is certain that nobody has the Session open. The other way round, they
  # might belong to one that somebody has just started, and be killed.
  defp left_gone(id, timeout) do
    left = parts(id)
    if Names.whereis({:session, id}), do: :ok, else: Enum.each(left, &gone(&1, timeout))
  end

  # One that is closing answers nothing, and this returns once it is gone.
  defp running?(pid) do
    _children = Supervisor.count_children(pid)
    true
  catch
    :exit, _closed -> false
  end

  @doc """
  Has a whole Session end that can't go on, without waiting for that, and tells who waits for
  its start.
  """
  @spec give_up(String.t(), pid() | nil, term()) :: :ok
  def give_up(id, waiter, reason) do
    :ok = Waiter.tell(waiter, {:error, reason})
    # A supervisor can't stop while its child is what stops it.
    {:ok, _pid} = Task.start(Supervisor, :stop, [Names.whereis({:session, id}), :shutdown])
    :ok
  end

  @doc """
  Ends a Session of `Shifu.Sessions`, in the process that asks for that, so no other
  Session waits for it.
  """
  @spec close(String.t()) :: :ok | {:error, :not_found}
  def close(id) do
    pid = Names.whereis({:session, id})

    if pid != nil and List.keymember?(DynamicSupervisor.which_children(Shifu.Sessions), pid, 1),
      do: stop(pid),
      else: {:error, :not_found}
  end

  defp stop(pid) do
    Supervisor.stop(pid, :shutdown)
  catch
    # Somebody else closed it at the same time.
    :exit, _gone -> :ok
  end

  @doc """
  Starts the processes of a line.

    * `{:prepared, given, opts}` - the main line, from `prepare/1`
    * `{:fork, opts}` - a fork, with the options of `Shifu.Kernel.Thread.start_link/1`
    * the options of `Shifu.start_session/1` - the main line, for a supervisor of the
      application. It waits as `start/1` does, and that supervisor with it.
  """
  @spec start_link(prepared() | {:fork, keyword()} | keyword()) ::
          Supervisor.on_start() | {:error, term()}
  def start_link({:prepared, _given, opts} = prepared), do: start_tree(prepared, opts[:id])
  def start_link({:fork, opts} = fork), do: start_tree(fork, line(opts))

  def start_link(opts) do
    with {:ok, prepared} <- prepare(opts), do: start(prepared, &start_link/1)
  end

  defp start_tree(arg, line),
    do: Supervisor.start_link(__MODULE__, arg, name: Names.via({:session, line}))

  @impl Supervisor
  def init({:prepared, given, opts}) do
    id = opts[:id]

    # A function, so that no log of a supervisor shows the options of the plugins.
    init_line(
      id: id,
      tape: Tape.new(id, opts[:tape]),
      line: Lines.main(),
      given: fn -> given end,
      snapshot_every: opts[:snapshot_every],
      max_proposals: opts[:max_proposals],
      max_run_restarts: opts[:max_run_restarts],
      plugin_restart_delay: opts[:plugin_restart_delay],
      leftover_timeout: opts[:leftover_timeout],
      hibernate_after: @hibernate_after,
      waiter: opts[:waiter],
      worked: :atomics.new(1, [])
    )
  end

  def init({:fork, opts}), do: init_line(opts)

  # The name of this process is taken by now, so whatever has one of those below it is left
  # by one that was killed.
  defp init_line(opts) do
    line = line(opts)
    timeout = Keyword.fetch!(opts, :leftover_timeout)
    Enum.each(parts(line), &gone(&1, timeout))

    idle = Keyword.take(opts, [:hibernate_after])
    workers = [name: Names.via({:workers, line})] ++ idle
    forks = [name: Names.via({:forks, line})] ++ idle

    children = [
      Supervisor.child_spec({Thread, opts}, shutdown: shutdown(opts[:tape])),
      {Plugins, line},
      Supervisor.child_spec({Task.Supervisor, workers}, id: :workers),
      # Last, so forks are ended first: they may need what is above.
      Supervisor.child_spec({DynamicSupervisor, forks}, id: :forks)
    ]

    # A Run has to reach its own limit before the whole line is given up.
    max_restarts = max(10, 2 * opts[:max_run_restarts])
    Supervisor.init(children, strategy: :rest_for_one, max_restarts: max_restarts, max_seconds: 5)
  end

  # It writes something as it ends, and an adapter says how long that may take.
  defp shutdown(%Tape{opts: opts}) do
    case Keyword.get(opts, :timeout, 5_000) do
      :infinity -> :infinity
      timeout -> timeout + 5_000
    end
  end

  defp line(opts), do: Names.line(Keyword.fetch!(opts, :id), Keyword.fetch!(opts, :line))

  # Forks first, as when it closes.
  defp parts(line) do
    for part <- [:forks, :workers, :plugins, :thread],
        pid = Names.whereis({part, line}),
        do: pid
  end

  # They are ending already, for the same reason: with `:shutdown` a thread would write that
  # its Session was closed.
  defp gone(pid, timeout) do
    GenServer.stop(pid, :killed, timeout)
  catch
    :exit, {:timeout, _call} ->
      Process.exit(pid, :kill)
      gone(pid, timeout)

    :exit, _gone ->
      :ok
  end
end
