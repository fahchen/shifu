defmodule Shifu.BranchFailureTest do
  @moduledoc "Branches of which a supervisor or the storage fails."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Entry
  alias Shifu.Forked
  alias Shifu.Kernel.Names
  alias Shifu.Tape

  defmodule CutTape do
    @moduledoc """
    A Tape in memory of which parts can be cut off: `:reads`, and appends to the
    `:main` line or to a `:branch`. `:cut` is an agent that holds which are.
    """

    @behaviour Shifu.Tape

    @impl Shifu.Tape
    def append(id, expected, entries, opts) do
      lines = for %{branch: branch} <- entries, do: if(branch, do: :branch, else: :main)

      if Enum.any?(lines, &cut?(opts, &1)),
        do: {:error, :broken},
        else: Tape.Memory.append(id, expected, entries, opts)
    end

    @impl Shifu.Tape
    def read(id, from, opts),
      do: if(cut?(opts, :reads), do: {:error, :broken}, else: Tape.Memory.read(id, from, opts))

    @impl Shifu.Tape
    def save_snapshot(id, snapshot, opts), do: Tape.Memory.save_snapshot(id, snapshot, opts)

    @impl Shifu.Tape
    def load_snapshot(id, opts), do: Tape.Memory.load_snapshot(id, opts)

    defp cut?(opts, part), do: Agent.get(Keyword.fetch!(opts, :cut), &(part in &1))
  end

  defmodule Unfinished do
    @moduledoc "Has a branch call a tool for the last input, once the test lets it."
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_agent, opts), do: %{private: %{todo: false, test: opts[:test]}}

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :input_received, data: %{content: "work"}}),
      do: put_private(session, :todo, true)

    def apply_entry(session, %{type: :call_requested, data: %{tool: "held"}}),
      do: put_private(session, :todo, false)

    def apply_entry(session, _entry), do: session

    @impl Shifu.Plugin
    def propose(%{branch: branch, private: %{todo: true, test: test}}) when branch != nil do
      send(Shifu.Held.pid(test), {:proposing, self()})
      receive(do: (:go_on -> {:ok, [call("held", %{})]}))
    end

    def propose(_session), do: :pass
  end

  setup context do
    {:ok, cut} = Agent.start_link(fn -> [] end)
    {_adapter, opts} = context.storage
    storage = {CutTape, Keyword.put(opts, :cut, cut)}
    %{cut: cut, storage: storage, toolbox: Forked.toolbox(self())}
  end

  defp cut(context, parts), do: Agent.update(context.cut, fn _were -> parts end)

  # A write that fails has the line give up its state, which can't be read then.
  defp break(context, agent, parts, opts \\ []) do
    cut(context, [:reads | parts])

    assert {:error, _reason} =
             Shifu.append(agent, make_ref(), Entry.custom("note", nil), opts)
  end

  defp ends(model), do: assert_receive({:DOWN, _monitor, :process, ^model, _reason}, 2_000)

  defp open(context),
    do: start(context, plugins: Forked.plugins(), toolbox: context.toolbox)

  # A branch whose model waits until the test says what to answer.
  defp running(context, agent, id, opts \\ []) do
    :ok = Shifu.fork(agent, "wait #{id}", [id: id, from: 0] ++ opts)
    assert_receive {:waiting, ^id, model, _context}, 2_000
    {model, name(context, id)}
  end

  test "a branch that can't be started is an error of its call, once", context do
    agent = open(context)
    # One of its processes finds its name taken.
    for number <- 1..9 do
      line = {context.id, "#{number}"}
      {:ok, _registry} = Registry.register(Shifu.Registry, {:plugin_manager, line}, nil)
    end

    :ok = Shifu.fork(agent, "wait a", id: "a")
    assert {:error, {:exit, reason}} = await(fn -> outcome(context, "a") end)
    assert reason =~ "failed to start child: Shifu.Kernel.Plugins"

    # The line that asked for it goes on.
    assert Map.get(Shifu.status(agent), :branches, %{}) == %{}
    assert send_and_wait(agent, "m1", "hi") == :ok
  end

  test "a branch that is given up takes those below with it", context do
    agent = open(context)
    {_model, outer} = running(context, agent, "a")
    {_model, inner} = running(context, agent, "b", branch: outer)

    Process.exit(Names.whereis({:branch_supervisor, {context.id, outer}}), :kill)
    assert {:error, _reason} = await(fn -> outcome(context, "a") end)

    assert Shifu.status(agent, branch: inner) == {:rejected, :branch_finished}
    assert Map.get(Shifu.status(agent), :branches, %{}) == %{}

    # From the Tape alone, too.
    :ok = Shifu.close_session(context.id)
    agent = open(context)
    assert Shifu.status(agent, branch: inner) == {:rejected, :branch_finished}
    assert Map.get(Shifu.status(agent), :branches, %{}) == %{}
  end

  test "a stop of the Run ends the forks in it, also while it can't be written", context do
    agent = open(context)
    {model, _branch} = running(context, agent, "a", background: false)
    Process.monitor(model)

    break(context, agent, [:main])
    assert Shifu.stop(agent, "s1", :run) == {:error, :rebuilding}
    ends(model)

    cut(context, [])
    assert await(fn -> outcome(context, "a") end) == {:cancelled, nil}
    assert Shifu.stop(agent, "s1", :run) == :ok
  end

  test "a branch that is told to end before it has read the Tape ends once it has", context do
    agent = open(context)
    {model, branch} = running(context, agent, "a", background: false)
    Process.monitor(model)

    cut(context, [:reads])
    line = {:branch, {context.id, branch}}
    before = Names.whereis(line)
    Process.exit(before, :kill)
    await(fn -> Names.whereis(line) not in [nil, before] end)

    assert Shifu.stop(agent, "s1", :run) == :ok
    cut(context, [])
    ends(model)
    assert await(fn -> outcome(context, "a") end) == {:cancelled, nil}
  end

  test "a stop in a branch ends its calls and forks while the storage is down", context do
    agent = open(context)
    {model, branch} = running(context, agent, "a")
    :ok = Shifu.fork(agent, "wait b", id: "b", from: 0, branch: branch, background: false)
    assert_receive {:waiting, "b", below, _context}, 2_000
    # The call of the fork is written, and the branch below has its word.
    Enum.each([model, below], &Process.monitor/1)

    break(context, agent, [:main, :branch], branch: branch)
    assert Shifu.stop(agent, "s1", :run, %{}, branch: branch) == {:error, :rebuilding}
    ends(model)
    ends(below)

    cut(context, [])
    assert await(fn -> outcome(context, "b") end) == {:cancelled, nil}
    assert await(fn -> outcome(context, "a") end) == {:cancelled, nil}
  end

  test "a branch ends what it has called before it was told what to do", context do
    toolbox = Map.put(context.toolbox, "held", held(self(), "held"))
    plugins = [{Unfinished, test: self()} | Forked.plugins()]
    agent = start(context, plugins: plugins, toolbox: toolbox)
    :ok = send_and_wait(agent, "m1", "work")
    rest(context)

    :ok = Shifu.fork(agent, "go on", id: "a")
    assert_receive {:proposing, round}, 2_000
    [{call, _fork}] = Map.to_list(Shifu.status(agent).calls)
    :ok = Shifu.stop(agent, "s1", call)
    send(round, :go_on)

    assert await(fn -> outcome(context, "a") end) == {:cancelled, nil}
    branch = line(context, name(context, "a"))
    asked = for %{type: :call_requested, number: number} <- branch, do: number
    ended = for %{type: :call_finished, data: data} <- branch, do: data.call_id
    assert [_one] = asked
    assert asked -- ended == []
  end
end
