defmodule Shifu.SessionCase do
  @moduledoc """
  For tests that run a Session. Each gets storage of its own.
  """

  use ExUnit.CaseTemplate

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Held
  alias Shifu.Kernel.Groups
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Queue
  alias Shifu.Kernel.Runtime
  alias Shifu.Plugins.Model
  alias Shifu.Plugin
  alias Shifu.Session
  alias Shifu.StaysOpen
  alias Shifu.Tape
  alias Shifu.Toolbox

  using do
    quote do
      import Shifu.SessionCase
      @moduletag :capture_log
    end
  end

  setup context do
    # ExUnit stops supervised children before running on_exit callbacks.
    faults = start_storage(FaultyTape)
    server = start_storage(Tape.Memory)
    id = "#{context.module}.#{context.test}"
    storage = {FaultyTape, server: server, faults: faults}

    on_exit({:session, id}, fn -> Shifu.close_session(id) end)
    %{id: id, faults: faults, storage: storage, tape: Tape.new(id, storage)}
  end

  defp start_storage(module) do
    {:ok, pid} = module.start_link([])
    Process.unlink(pid)
    on_exit(fn -> Agent.stop(pid) end)
    pid
  end

  @doc """
  Starts the Session of the test.

  Besides the usual options it takes `:toolbox`, the tools for a `Shifu.Toolbox`, and
  `run: :stays_open` for a `Shifu.StaysOpen`. Without that, a Run in which no plugin has
  anything to do is over at once.
  """
  @spec start(map(), keyword()) :: Shifu.session()
  def start(context, opts \\ []) do
    on_exit({:session, context.id}, fn -> Shifu.close_session(context.id) end)
    {:ok, session} = Shifu.start_session(options(context, opts))
    started(context, session)
  end

  # Until the processes of plugins are there, the Session does nothing yet.
  defp started(context, session) do
    await(fn -> not match?(%{state: :starting}, Shifu.status(session)) end)

    # Nor has it written its list of plugins, which a fault set up after this mustn't
    # hit.
    await(fn -> listed?(context) or match?(%{state: :storage_down}, Shifu.status(session)) end)
    session
  end

  # Read past the faults, and whatever else the test has done to the storage.
  defp listed?(context) do
    {module, opts} = context.storage
    under = if opts[:server], do: Tape.Memory, else: Keyword.get(opts, :adapter, module)
    {:ok, lines} = under.read(context.id, %{}, opts)
    lines |> Map.get("main", []) |> Enum.any?(&(&1.type == :plugins_changed))
  end

  defp options(context, opts) do
    {toolbox, opts} = Keyword.pop(opts, :toolbox, %{})
    {plugins, opts} = Keyword.pop(opts, :plugins, [])
    {run, opts} = Keyword.pop(opts, :run)
    plugins = Enum.concat(plugins, [{Toolbox, tools: toolbox}])
    plugins = if run == :stays_open, do: Enum.concat(plugins, [StaysOpen]), else: plugins
    plugins = Held.name(without_delay(plugins))
    # Tests don't wait as long as an application does.
    defaults = [id: context.id, tape: context.storage, plugin_restart_delay: 20]
    Keyword.merge(defaults, [plugins: plugins] ++ opts)
  end

  @doc "Sends an input and waits for its answer."
  @spec send_and_wait(Shifu.session(), term(), term(), map()) :: Shifu.reply()
  def send_and_wait(session, input_id, content, meta \\ %{}) do
    {:ok, ref} = Shifu.push(session, {:user, content}, id: input_id, meta: meta)
    Shifu.await_reply(ref, 3_000)
  end

  @doc """
  Has an input written into the Run that is open, as one that a plugin proposes is, or sends it
  if there is none. For what is about entries, whatever the Runs are.
  """
  @spec say_inside(Shifu.session(), term(), term(), map()) :: Shifu.reply()
  def say_inside(session, input_id, content, meta \\ %{}) do
    if run_open?(session, "main"),
      do: take(session, Entry.input_received(input_id, content), meta: meta),
      else: send_and_wait(session, input_id, content, meta)
  end

  @doc "Sends an input that is to wait for the next Run, and doesn't wait for its answer."
  @spec send_on(Shifu.session(), term(), term()) :: :ok
  def send_on(session, input_id, content) do
    {:ok, _ref} = Shifu.push(session, {:user, content}, id: input_id)
    :ok
  end

  @doc """
  Pushes something and waits for its answer.

  While a Run is open, a call is written into that Run, as one from inside is. Pushed, it would
  wait for the next Run.
  """
  @spec push_and_wait(Shifu.session(), tuple(), keyword()) :: Shifu.reply()
  def push_and_wait(session, what, opts) do
    with {:call, tool, args} <- what, true <- run_open?(session, opts[:line]) do
      call = [source: {:app, Keyword.fetch!(opts, :id)}, background: opts[:background]]
      take(session, Entry.call_requested(tool, args, call), opts)
    else
      _pushed ->
        {:ok, ref} = Shifu.push(session, what, opts)
        Shifu.await_reply(ref, 3_000)
    end
  end

  @doc "How much the main line has that waits for the next Run, also while it is starting."
  @spec in_queue(map()) :: non_neg_integer()
  def in_queue(context),
    do: Queue.count(:sys.get_state(Shifu.thread(context.id)).runtime.queue)

  # While the plugins start again, the status doesn't say.
  defp run_open?(session, line, left \\ 100) do
    case Shifu.status(session, line: line) do
      %{state: :starting} when left > 0 ->
        Process.sleep(10)
        run_open?(session, line, left - 1)

      status ->
        match?(%{run: %{}}, status)
    end
  end

  defp take(session, entry, opts) do
    entry = put_in(entry.data.meta, Keyword.get(opts, :meta, %{}))
    line = opts[:line]
    name = if is_binary(session), do: Shifu.thread(session, line || "main"), else: session
    GenServer.call(name, {:take, entry})
  catch
    :exit, {reason, _call} -> {:error, {:no_reply, reason}}
  end

  @doc "How all calls of the main line have ended, also those that nobody wrote that of."
  @spec outcomes(map()) :: [{Entry.call_id(), Entry.outcome(), term()}]
  def outcomes(context) do
    endings(for %{line: "main"} = entry <- all_entries(context), do: entry)
  end

  @doc "The same for these entries, which are those of one line or of one path."
  @spec endings([Entry.t()]) :: [{Entry.call_id(), Entry.outcome(), term()}]
  def endings(entries) do
    {all, _session} =
      Enum.reduce(entries, {[], Session.new("s_1")}, fn entry, {all, session} ->
        session = follow(session, entry)
        lost = Plugin.lost_calls(entry, session)
        ended = for %{type: :call_finished, data: data} <- [entry | lost], do: data
        {all ++ for(d <- ended, do: {d.call_id, d.outcome, d.value}), session}
      end)

    all
  end

  # A fork ends what was open on the line it is from, which isn't among these.
  defp follow(%{calls: calls} = session, %{type: :call_finished, data: %{call_id: id}})
       when not is_map_key(calls, id),
       do: session

  defp follow(session, entry),
    do: Session.record(%{session | number: entry.number - 1}, entry)

  @doc "Opens a fork and waits for the answer to that, as `push_and_wait/3` does with a call."
  @spec fork_and_wait(Shifu.session(), term(), keyword()) :: Shifu.reply()
  def fork_and_wait(session, text, opts) do
    if run_open?(session, opts[:line]) do
      args = Map.new([text: text, from: opts[:from]] ++ Keyword.take(opts, [:timeout, :plugins]))
      call = [source: {:app, opts[:id]}, background: Keyword.get(opts, :background, true)]
      take(session, Entry.fork_requested(args, call), opts)
    else
      {:ok, ref} = Shifu.fork(session, text, opts)
      Shifu.await_reply(ref, 3_000)
    end
  end

  @doc "The plugins, with a model that sends a failed request again at once by default."
  @spec without_delay([Shifu.Plugin.spec()]) :: [Shifu.Plugin.spec()]
  def without_delay(plugins) do
    Enum.map(plugins, fn
      {Model, opts} -> {Model, Keyword.put_new(opts, :retry_delay, 0)}
      other -> other
    end)
  end

  @doc "Starts the Session again after it broke. Its names may still be taken for a moment."
  @spec start_again(map(), keyword()) :: Shifu.session()
  def start_again(context, opts) do
    options = options(context, opts)
    await(fn -> match?({:ok, _pid}, Shifu.start_session(options)) end)
    started(context, context.id)
  end

  @doc "The process that holds the line of the Session of the test."
  @spec thread(map()) :: pid() | nil
  def thread(context), do: Names.whereis({:thread, context.id})

  @doc "The process that runs the code of a plugin of the main line."
  @spec plugin(map(), Shifu.Plugin.id()) :: pid() | nil
  def plugin(context, id), do: Names.whereis({:plugin, context.id, id})

  @doc """
  The task that runs a call right now, `nil` if none does.

  Besides the context of a test it takes whatever else has the `id` of the Session.
  """
  @spec worker(%{:id => String.t(), optional(atom()) => term()}, Shifu.Entry.call_id()) ::
          pid() | nil
  def worker(%{id: id}, {line, _number} = call_id) do
    Enum.find_value(plugins(id, line), fn plugin ->
      case :sys.get_state(plugin).executions do
        %{^call_id => %{task: %Task{pid: pid}}} -> pid
        _not_here -> nil
      end
    end)
  catch
    # One of them is gone meanwhile.
    :exit, _reason -> nil
  end

  @doc "Whether a call has its result, and that isn't written yet."
  @spec done?(map(), Shifu.Entry.call_id()) :: boolean()
  def done?(context, call_id) do
    open = :sys.get_state(thread(context)).runtime.calls.open
    match?(%{^call_id => %{status: :finished}}, open)
  end

  # The process of each plugin of a line.
  defp plugins(id, line) do
    children = DynamicSupervisor.which_children(Names.via({:plugins, Names.line(id, line)}))
    for {:undefined, pid, :worker, [Shifu.Kernel.Plugin]} <- children, do: pid
  end

  @doc "Kills that one and waits for the next."
  @spec crash_plugin(map(), Shifu.Plugin.id()) :: pid()
  def crash_plugin(context, id) do
    pid = plugin(context, id)
    Process.exit(pid, :kill)
    await(fn -> with next when next != pid <- plugin(context, id), do: next end)
  end

  @doc "As if the process of a plugin had broken five times in a row, just now."
  @spec last_try(map(), Shifu.Plugin.id()) :: :ok
  def last_try(context, id) do
    now = System.monotonic_time(:millisecond)
    :sys.replace_state(thread(context), &put_in(&1.plugins.crashes[id], {5, now}))
    :ok
  end

  @doc """
  Waits until the Session has nothing left to do, and returns the state of its
  thread.

  By then it has gone through everything that was sent before.
  """
  @spec rest(map()) :: Shifu.Kernel.Thread.t()
  def rest(context) do
    await(fn ->
      # First those that have something to tell the thread.
      ended? = calls_settled?(context)
      retrying? = retrying?(context)
      state = :sys.get_state(thread(context))
      %{reading: reading, jobs: jobs} = state.runtime.news

      if ended? and reading == nil and :queue.is_empty(jobs) and
           (at_rest?(state.runtime) or
              (retrying? and match?(%{by: by} when by != nil, state.runtime.group))),
         do: state
    end)
  end

  @doc "Whether every call of the main line that was started runs, or waits to run again."
  @spec calls_settled?(%{:id => String.t(), optional(atom()) => term()}) :: boolean()
  def calls_settled?(%{id: id}) do
    Enum.all?(plugins(id, "main"), fn plugin ->
      executions = :sys.get_state(plugin).executions
      Enum.all?(executions, fn {_id, %{state: state}} -> state in [:running, :waiting] end)
    end)
  catch
    :exit, _gone -> false
  end

  @doc "Whether a callback of a plugin broke and waits for its next try, and a group for it."
  @spec retrying?(%{:id => String.t(), optional(atom()) => term()}) :: boolean()
  def retrying?(%{id: id}) do
    Enum.any?(plugins(id, "main"), fn plugin ->
      executions = :sys.get_state(plugin).executions
      Enum.any?(executions, &match?({{:callback, _ref}, %{state: :waiting}}, &1))
    end)
  catch
    :exit, _gone -> false
  end

  defp at_rest?(%{group: nil, advancing?: false} = runtime),
    do: Runtime.current?(runtime) or not runtime.set_up?

  # It has tried to catch up with the Tape, and does so again after a while.
  defp at_rest?(%{replays: tries, group: %{by: nil, timer: timer}})
       when tries > 0 and timer != nil,
       do: true

  defp at_rest?(_runtime), do: false

  @doc "Suspends the thread once it rests, so what comes after that stays in its mailbox."
  @spec suspend(map()) :: pid()
  def suspend(context) do
    _state = rest(context)
    pid = thread(context)
    :ok = :sys.suspend(pid)
    pid
  end

  @doc "Kills the thread of the main line, and waits until the next one has read the Tape."
  @spec crash(map()) :: :ok
  def crash(context) do
    old = thread(context)
    Process.exit(old, :kill)
    read_again(context, old)
  end

  @doc """
  Has what broke tried again now, as if the pause before that was over, and waits until
  that is done.
  """
  @spec next_try(map()) :: Shifu.Kernel.Thread.t()
  def next_try(context) do
    :ok = try_now(thread(context))
    rest(context)
  end

  @doc """
  Has what broke, or is about to, go through `count` more tries. There are 5 after the first
  one.
  """
  @spec more_tries(map(), pos_integer()) :: Shifu.Kernel.Thread.t()
  def more_tries(context, count \\ 5) do
    _state = rest(context)
    for(_try <- 1..count, do: next_try(context)) |> List.last()
  end

  @doc """
  Has what breaks on a fork go through all tries it has after the first one. The context has
  the name of its processes as the `id`.
  """
  @spec more_tries_on_fork(%{id: String.t()}) :: :ok
  def more_tries_on_fork(line) do
    for _try <- 1..5 do
      await(fn -> retrying?(line) end)
      :ok = try_now(thread(line))
    end

    :ok
  end

  @doc "Has what broke on a line tried again now, without waiting for what comes of it."
  @spec try_now(pid()) :: :ok
  def try_now(thread) do
    :sys.replace_state(thread, fn state ->
      %{state | runtime: Groups.retry_now(state.runtime)}
    end)

    :ok
  end

  @doc """
  Has the line read the Tape again, while whatever runs for it goes on, and waits until it has.
  """
  @spec reread(map()) :: :ok
  def reread(context) do
    :ok = outdate(context)

    await(fn ->
      %{runtime: runtime} = :sys.get_state(thread(context))
      runtime.inbox == [] and Runtime.current?(runtime)
    end)

    :ok
  end

  @doc """
  Has the line take its state for outdated, as after a change of its plugins, so that it reads
  the Tape again.
  """
  @spec outdate(map()) :: :ok
  def outdate(context) do
    thread = thread(context)
    :sys.replace_state(thread, &put_in(&1.runtime.outdated?, true))
    # Anything that has it look for what is due.
    GenServer.cast(thread, {:heard, %{}, []})
  end

  # Or has found that it can't.
  defp read_again(context, old) do
    await(fn -> thread(context) not in [nil, old] end)

    await(fn ->
      %{runtime: runtime} = :sys.get_state(thread(context))
      (Runtime.current?(runtime) and not runtime.starting?) or runtime.failures > 0
    end)

    :ok
  end

  @doc """
  Kills the thread of the main line, or everything in its Session. It is called by a line as
  it writes. A fork may go on for a moment in the first case, though nobody hears of it.

  The supervisor goes first. One that hears that the thread died while it is still
  alive starts the next one, which may lose a call of its own before it dies, too.
  """
  @spec die(:thread | :session) :: nil | :ok
  def die(what) do
    [{:thread, line}] = Registry.keys(Shifu.Registry, self())
    id = with {session_id, _fork} <- line, do: session_id
    if what == :session, do: Process.exit(Names.whereis({:session, id}), :kill)
    Process.exit(Names.whereis({:thread, id}), :kill)
    if what == :session, do: gone_with_the_rest()
  end

  @doc "Has the line that is writing right now, which calls this, end once its supervisor does."
  @spec gone_with_the_rest() :: true
  def gone_with_the_rest do
    receive do
      {:EXIT, _supervisor, _reason} -> Process.exit(self(), :kill)
    end
  end

  @doc """
  Has something sent to the line that is writing right now, which calls this, and waits until
  it is there.
  """
  @spec meanwhile((-> term())) :: :ok
  def meanwhile(fun) do
    {:message_queue_len, before} = Process.info(self(), :message_queue_len)
    spawn(fun)
    await_mail(self(), before + 1)
  end

  @doc "Waits until a process that is writing has that many messages to take after that."
  @spec await_mail(pid(), pos_integer()) :: :ok
  def await_mail(pid, count \\ 1) do
    await(fn ->
      {:message_queue_len, length} = Process.info(pid, :message_queue_len)
      length >= count
    end)

    :ok
  end

  @doc """
  Waits until the function returns something that is true, and returns that.

  Fails once it has waited for too long, and says for which function.
  """
  @spec await((-> term()), non_neg_integer()) :: term()
  def await(fun, tries \\ 400) do
    found = Enum.find_value(1..tries, fn _try -> fun.() || pause() end)
    found || ExUnit.Assertions.flunk("waited too long for #{inspect(fun)}")
  end

  defp pause do
    Process.sleep(5)
    nil
  end

  @doc """
  What is on the Tape, all lines in one order, without the lists of plugins.
  `Shifu.PluginListTest` is about those.

  The numbers of the entries are those on the Tape. A list takes one of its own, so
  the first of these is `{"main", 2}` on a new Tape.
  """
  @spec entries(map()) :: [Shifu.Entry.t()]
  def entries(context), do: Enum.reject(all_entries(context), &(&1.type == :plugins_changed))

  @doc "The same with the lists of plugins."
  @spec all_entries(map()) :: [Shifu.Entry.t()]
  def all_entries(context) do
    {:ok, lines} = Tape.Memory.read(context.id, %{}, elem(context.storage, 1))
    {:ok, entries} = Lines.merge(%Lines{}, lines)
    entries
  end

  @doc "The types of those entries."
  @spec types(map()) :: [atom()]
  def types(context), do: Enum.map(entries(context), & &1.type)

  @doc "Waits until no Run is open on the main line and nothing opens the next one."
  @spec await_idle(map()) :: :ok
  def await_idle(context) do
    await(fn ->
      runtime = rest(context).runtime
      runtime.idle? and not runtime.starting? and Runtime.current?(runtime)
    end)

    :ok
  end

  @doc "Whether the main line has ended its last Run because the request to the model failed."
  @spec model_failed?(map()) :: boolean()
  def model_failed?(context) do
    match?(
      %{type: :run_finished, data: %{status: :failed, reason: {:model_failed, _why}}},
      context |> entries() |> Enum.filter(&(&1.line == "main")) |> List.last()
    )
  end

  @doc "Entries, or their types, without the start and the end of each Run."
  @spec without_runs([Shifu.Entry.t() | atom()]) :: [Shifu.Entry.t() | atom()]
  def without_runs(entries) do
    Enum.reject(entries, fn entry ->
      type = if is_atom(entry), do: entry, else: entry.type
      type in [:run_started, :run_finished]
    end)
  end
end
