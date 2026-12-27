defmodule Shifu.SessionCase do
  @moduledoc """
  For tests that run a Session. Each gets storage of its own.
  """

  use ExUnit.CaseTemplate

  alias Shifu.DefaultLoop
  alias Shifu.FaultyTape
  alias Shifu.Held
  alias Shifu.Kernel.Names
  alias Shifu.Tape
  alias Shifu.Toolbox

  using do
    quote do
      import Shifu.SessionCase
      @moduletag :capture_log
    end
  end

  setup context do
    faults = start_supervised!(FaultyTape)
    server = start_supervised!(Tape.Memory)
    id = "#{context.module}.#{context.test}"
    storage = {FaultyTape, server: server, faults: faults}

    on_exit(fn -> Shifu.close_session(id) end)
    %{id: id, faults: faults, storage: storage, tape: Tape.new(id, storage)}
  end

  @doc """
  Starts the Session of the test.

  Besides the usual options it takes `:toolbox`, the tools for a `Shifu.Toolbox`.
  """
  @spec start(map(), keyword()) :: Shifu.agent()
  def start(context, opts \\ []) do
    {:ok, agent} = Shifu.start_session(options(context, opts))
    started(agent)
  end

  # Until the processes of plugins are there, the Session does nothing yet.
  defp started(agent) do
    await(fn -> not match?(%{state: :starting}, Shifu.status(agent)) end)
    agent
  end

  defp options(context, opts) do
    {toolbox, opts} = Keyword.pop(opts, :toolbox, %{})
    {plugins, opts} = Keyword.pop(opts, :plugins, [])
    plugins = Enum.concat(plugins, [{Toolbox, tools: toolbox}])
    [id: context.id, tape: context.storage, plugins: Held.name(without_delay(plugins))] ++ opts
  end

  @doc "Sends an input and waits for its answer."
  @spec send_and_wait(Shifu.agent(), term(), term(), map()) :: Shifu.reply()
  def send_and_wait(agent, input_id, content, meta \\ %{}) do
    {:ok, ref} = Shifu.send_input(agent, input_id, content, meta)
    Shifu.await_reply(ref)
  end

  @doc "The plugins, with a loop that sends a failed request again at once by default."
  @spec without_delay([Shifu.Plugin.spec()]) :: [Shifu.Plugin.spec()]
  def without_delay(plugins) do
    Enum.map(plugins, fn
      DefaultLoop -> {DefaultLoop, retry_delay: 0}
      {DefaultLoop, opts} -> {DefaultLoop, Keyword.put_new(opts, :retry_delay, 0)}
      other -> other
    end)
  end

  @doc "Starts the Session again after it broke. Its names may still be taken for a moment."
  @spec start_again(map(), keyword()) :: Shifu.agent()
  def start_again(context, opts) do
    options = options(context, opts)
    await(fn -> match?({:ok, _pid}, Shifu.start_session(options)) end)
    started(Shifu.agent(context.id))
  end

  @doc "The process that owns the Session of the test."
  @spec pid(map()) :: pid() | nil
  def pid(context), do: Names.whereis({:agent, context.id})

  @doc "The process that holds the line of the Session of the test."
  @spec branch(map()) :: pid() | nil
  def branch(context), do: Names.whereis({:branch, context.id})

  @doc """
  Waits until the Session has nothing left to do, and returns the state of its
  branch.

  By then it has gone through everything that was sent before.
  """
  @spec rest(map()) :: Shifu.Kernel.Branch.t()
  def rest(context) do
    await(fn ->
      %{busy: busy, jobs: jobs} = :sys.get_state(pid(context))
      state = :sys.get_state(branch(context))
      # With the setup there and no read tried, the read is still to come.
      read_due? = state.set_up? and not state.tried?

      if busy == nil and :queue.is_empty(jobs) and not read_due? and at_rest?(state.runtime),
        do: state
    end)
  end

  # A snapshot is saved without the branch waiting for it, so that is looked at, too.
  defp at_rest?(%{round: nil, storing: nil, advancing?: false, requests: requests}),
    do: :gen_server.reqids_size(requests.asked) == 0

  defp at_rest?(_runtime), do: false

  @doc "Suspends the branch once it rests, so what comes after that stays in its mailbox."
  @spec suspend(map()) :: pid()
  def suspend(context) do
    _state = rest(context)
    pid = branch(context)
    :ok = :sys.suspend(pid)
    pid
  end

  @doc "Kills the agent and waits for the next one."
  @spec crash(map()) :: :ok
  def crash(context) do
    pid = pid(context)
    Process.exit(pid, :kill)
    await(fn -> pid(context) not in [nil, pid] end)
    _agent = started(Shifu.agent(context.id))
    # The branch has read the Tape for the new agent, or found that it can't.
    await(fn ->
      %{runtime: runtime} = :sys.get_state(branch(context))
      runtime.kernel != nil or runtime.failures > 0
    end)

    :ok
  end

  @doc "Kills the branch and waits until the next one has read the Tape."
  @spec crash_branch(map()) :: :ok
  def crash_branch(context) do
    pid = branch(context)
    Process.exit(pid, :kill)
    await(fn -> branch(context) not in [nil, pid] end)

    await(fn ->
      %{runtime: runtime} = :sys.get_state(branch(context))
      runtime.kernel != nil and not runtime.starting?
    end)
  end

  @doc """
  Kills the agent, or everything in its Session. It is called by the writer, which
  dies with the latter, and doesn't answer the agent before that.

  The supervisor goes first. One that hears that the agent died while it is still
  alive starts the next agent, which may lose a call of its own before it dies, too.
  """
  @spec die(:agent | :session) :: nil | :ok
  def die(what) do
    # The supervisor of the Session.
    [session | _others] = Process.get(:"$ancestors")
    [{:tape_writer, id}] = Registry.keys(Shifu.Registry, self())
    agent = Names.whereis({:agent, id})
    if what == :session, do: Process.exit(session, :kill)
    Process.exit(agent, :kill)
    # The writer must not go on: the group would be answered for.
    if what == :session, do: Process.sleep(:infinity)
  end

  @doc """
  Waits until the function returns something that is true, and returns that.

  Fails with a `FunctionClauseError` once it has waited for too long.
  """
  @spec await((-> term()), non_neg_integer()) :: term()
  def await(fun, left \\ 400) when left > 0 do
    with nothing when nothing in [nil, false] <- fun.() do
      Process.sleep(5)
      await(fun, left - 1)
    end
  end

  @doc "What is on the Tape."
  @spec entries(map()) :: [Shifu.Entry.t()]
  def entries(context) do
    {:ok, entries} = Tape.Memory.read(context.id, 1, elem(context.storage, 1))
    entries
  end

  @doc "The types of the entries on the Tape."
  @spec types(map()) :: [atom()]
  def types(context), do: Enum.map(entries(context), & &1.type)
end
