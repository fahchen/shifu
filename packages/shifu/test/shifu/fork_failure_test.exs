defmodule Shifu.ForkFailureTest do
  @moduledoc "Forks of which a supervisor or the storage fails."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Entry
  alias Shifu.Forked
  alias Shifu.Kernel.Names
  alias Shifu.Tape

  defmodule CutTape do
    @moduledoc """
    A Tape in memory of which parts can be cut off: `:reads`, and appends to the
    `:main` line or to a `:fork`. `:cut` is an agent that holds which are.
    """

    @behaviour Shifu.Tape

    @impl Shifu.Tape
    def append(id, line, expected, entries, opts) do
      if cut?(opts, if(line == "main", do: :main, else: :fork)),
        do: {:error, :broken},
        else: Tape.Memory.append(id, line, expected, entries, memory(opts))
    end

    @impl Shifu.Tape
    def read(id, seen, opts),
      do:
        if(cut?(opts, :reads),
          do: {:error, :broken},
          else: Tape.Memory.read(id, seen, memory(opts))
        )

    @impl Shifu.Tape
    def save_snapshot(id, line, snapshot, opts),
      do: Tape.Memory.save_snapshot(id, line, snapshot, memory(opts))

    @impl Shifu.Tape
    def load_snapshot(id, line, at_most, opts),
      do: Tape.Memory.load_snapshot(id, line, at_most, memory(opts))

    defp memory(opts), do: Keyword.take(opts, [:server])

    defp cut?(opts, part), do: Agent.get(Keyword.fetch!(opts, :cut), &(part in &1))
  end

  defmodule Unfinished do
    @moduledoc "Has a fork call a tool for the last input, once the test lets it."
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, opts), do: %{private: %{todo: false, test: opts[:test]}}

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :input_received, data: %{content: "work"}}),
      do: put_private(session, :todo, true)

    def apply_entry(session, %{type: :call_requested, data: %{tool: "held"}}),
      do: put_private(session, :todo, false)

    def apply_entry(session, _entry), do: session

    @impl Shifu.Plugin
    def propose(%{line: line, private: %{todo: true, test: test}}) when line != "main" do
      send(Shifu.Held.pid(test), {:proposing, self()})
      receive(do: (:go_on -> {:ok, [call("held", %{})]}))
    end

    def propose(_session), do: :pass
  end

  setup context do
    cut = start_supervised!({Agent, fn -> [] end}, id: make_ref())
    {_adapter, opts} = context.storage
    storage = {CutTape, Keyword.put(opts, :cut, cut)}
    %{cut: cut, storage: storage, toolbox: Forked.toolbox(self())}
  end

  defp cut(context, parts), do: Agent.update(context.cut, fn _were -> parts end)

  # A write that fails has the line give up its state, which can't be read then.
  defp break(context, session, parts, opts \\ []) do
    cut(context, [:reads | parts])

    assert {:error, _reason} =
             Shifu.append(session, make_ref(), Entry.custom_recorded("note", nil), opts)
  end

  defp ends(model), do: assert_receive({:DOWN, _monitor, :process, ^model, _reason})

  defp open(context),
    do: start(context, plugins: Forked.plugins(), toolbox: context.toolbox)

  # A fork whose model waits until the test says what to answer.
  defp running(context, session, id, opts \\ []) do
    :ok = fork_and_wait(session, "wait #{id}", [id: id, from: {"main", 0}] ++ opts)
    assert_receive {:waiting, ^id, model, _context}
    {model, name(context, id)}
  end

  test "a fork that can't be started is an error of its call, once", context do
    session = open(context)
    lines = for number <- 1..9, do: {context.id, "#{number}"}

    take = fn part ->
      for line <- lines, do: {:ok, _owner} = Registry.register(Shifu.Registry, {part, line}, nil)
    end

    # Names that are taken before the start are waited for, and the one of the thread is
    # looked at last. So once that is waited for, one of its processes finds its name taken.
    test = self()

    before =
      spawn_link(fn ->
        take.(:thread)
        send(test, :taken)
        receive(do: (:give_back -> :ok))
      end)

    assert_receive :taken
    :ok = fork_and_wait(session, "wait a", id: "a")
    await(fn -> Process.info(before, :monitored_by) != {:monitored_by, []} end)
    take.(:plugins)
    send(before, :give_back)
    assert {:error, {:exit, reason}} = await(fn -> outcome(context, "a") end)
    assert reason =~ "failed to start child: Shifu.Kernel.Plugins"

    # The line that asked for it goes on.
    assert Map.get(Shifu.status(session), :forks, %{}) == %{}
    assert send_and_wait(session, "m1", "hi") == :ok
  end

  test "a fork that is given up takes those below with it", context do
    session = open(context)
    {_model, outer} = running(context, session, "a")
    {_model, inner} = running(context, session, "b", line: outer)

    Process.exit(Names.whereis({:session, {context.id, outer}}), :kill)
    assert {:error, _reason} = await(fn -> outcome(context, "a") end)

    # While its process ends it doesn't answer.
    status = fn -> Shifu.status(session, line: inner) end

    assert await(fn -> with {:error, {:no_reply, _ended}} <- status.(), do: nil end) ==
             {:rejected, :fork_closed}

    assert Map.get(Shifu.status(session), :forks, %{}) == %{}

    # From the Tape alone, too.
    :ok = Shifu.close_session(context.id)
    session = open(context)
    assert Shifu.status(session, line: inner) == {:rejected, :fork_closed}
    assert Map.get(Shifu.status(session), :forks, %{}) == %{}
  end

  test "a stop of the Run ends the forks in it, also while it can't be written", context do
    session = open(context)
    {model, _line} = running(context, session, "a", background: false)
    Process.monitor(model)

    break(context, session, [:main])
    assert Shifu.stop(session, "s1", :run) == {:error, :storage_down}
    ends(model)

    cut(context, [])
    assert await(fn -> outcome(context, "a") end) == {:cancelled, nil}
    assert Shifu.stop(session, "s1", :run) == :ok
  end

  test "a fork that is told to end before it has read the Tape ends once it has", context do
    session = open(context)
    {model, line} = running(context, session, "a", background: false)
    Process.monitor(model)

    cut(context, [:reads])
    process = {:thread, {context.id, line}}
    before = Names.whereis(process)
    Process.exit(before, :kill)
    await(fn -> Names.whereis(process) not in [nil, before] end)

    assert Shifu.stop(session, "s1", :run) == :ok
    cut(context, [])
    ends(model)
    assert await(fn -> outcome(context, "a") end) == {:cancelled, nil}
  end

  test "a stop in a fork ends its calls and forks while the storage is down", context do
    session = open(context)
    {model, line} = running(context, session, "a")

    :ok =
      fork_and_wait(session, "wait b", id: "b", from: {"main", 0}, line: line, background: false)

    assert_receive {:waiting, "b", below, _context}
    # The call of the fork is written, and the fork below it has its word.
    Enum.each([model, below], &Process.monitor/1)

    break(context, session, [:main, :fork], line: line)
    assert Shifu.stop(session, "s1", :run, %{}, line: line) == {:error, :storage_down}
    ends(model)
    ends(below)

    cut(context, [])
    assert await(fn -> outcome(context, "b") end) == {:cancelled, nil}
    assert await(fn -> outcome(context, "a") end) == {:cancelled, nil}
  end

  test "a fork that is stopped while a plugin says what to do doesn't do that", context do
    toolbox = Map.put(context.toolbox, "held", held(self(), "held"))
    plugins = [{Unfinished, test: self()} | Forked.plugins()]
    session = start(context, plugins: plugins, toolbox: toolbox)
    :ok = send_and_wait(session, "m1", "work")
    await(fn -> Shifu.status(session).run == nil end)

    :ok = fork_and_wait(session, "go on", id: "a")
    assert_receive {:proposing, group}
    [{call, _fork}] = Map.to_list(Shifu.status(session).calls)
    :ok = Shifu.stop(session, "s1", call)
    send(group, :go_on)

    assert await(fn -> outcome(context, "a") end) == {:cancelled, nil}
    entries = line(context, name(context, "a"))
    asked = for %{type: :call_requested} = entry <- entries, do: Entry.position(entry)
    assert asked == []
  end
end
