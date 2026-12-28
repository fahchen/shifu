defmodule Shifu.BranchedTest do
  @moduledoc "One Tape with several lines: paths, numbers and what is computed from them."

  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.LinesTape
  alias Shifu.Tape
  alias Shifu.Tape.Jsonl
  alias Shifu.Tape.Jsonl.Log
  alias Shifu.Tape.Memory

  @at ~U[2026-12-23 12:30:00Z]

  # Notes what it is shown.
  defmodule Notes do
    use Shifu.Plugin

    alias Shifu.Plugin

    @impl Shifu.Plugin
    def apply_entry(session, entry) do
      seen = [{entry.position, entry.number} | Map.get(session.private, :seen, [])]
      Plugin.put_private(session, :seen, seen)
    end
  end

  # An adapter from before a snapshot could be asked for by position.
  defmodule Old do
    @behaviour Shifu.Tape

    defdelegate append(id, expected, entries, opts), to: Memory
    defdelegate save_snapshot(id, snapshot, opts), to: Memory
    defdelegate load_snapshot(id, opts), to: Memory

    # Entries as they were before they had a `branch` and a `number`.
    def read(id, from, opts) do
      {:ok, entries} = Memory.read(id, from, opts)
      {:ok, Enum.map(entries, &Map.drop(&1, [:branch, :number]))}
    end
  end

  # A `Memory` that keeps every snapshot, as `Jsonl` does, and counts the reads.
  defmodule Keeping do
    @behaviour Shifu.Tape

    defdelegate append(id, expected, entries, opts), to: Memory

    def read(id, from, opts) do
      :counters.add(opts[:reads], 1, 1)
      Memory.read(id, from, opts)
    end

    def save_snapshot(_id, snapshot, opts), do: Agent.update(opts[:kept], &[snapshot | &1])
    def load_snapshot(_id, opts), do: {:ok, Agent.get(opts[:kept], &List.first/1)}

    def load_snapshot(_id, at_most, opts) do
      early = &(&1.position <= at_most)
      {:ok, Agent.get(opts[:kept], &Enum.find(&1, early))}
    end
  end

  # Ends each Run at once.
  defmodule Done do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def propose(%{run: nil}), do: :pass
    def propose(_session), do: {:ok, [Shifu.Entry.run_finished(:done)]}
  end

  # Proposes what only the kernel writes, once.
  defmodule Branches do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def propose(%{run: nil}), do: :pass
    def propose(_session), do: {:ok, [Shifu.Entry.branched(0, nil)]}
  end

  defp initial(id, branch \\ nil) do
    {:ok, config} = Config.new([Notes])
    state = State.new(config, id, %{Notes => %{}})
    put_in(state.session.branch, branch)
  end

  # The state once the plugin has seen everything.
  defp load(tape, initial, to \\ nil) do
    {:ok, state, steps} = Storage.load(tape, initial, fn -> :ok end, to)
    {:ok, draft} = state |> Draft.new(@at) |> Draft.catch_up(steps)
    {state.session.position, draft.state}
  end

  defp seen(state), do: Enum.reverse(Map.get(state.session.private[Notes], :seen, []))

  defp memory(server, id, entries) do
    tape = Tape.new(id, {Memory, server: server})
    :ok = Tape.append(tape, 0, entries)
    tape
  end

  # The table in docs/architecture/branches.md: two branches of the main line.
  defp table do
    main = fn tape, entry -> LinesTape.add(tape, nil, entry) end

    tape =
      LinesTape.new()
      |> main.(Entry.input_received("m1", "look up two things"))
      |> then(&Enum.reduce(2..18, &1, fn step, tape -> main.(tape, Entry.custom("n", step)) end))
      |> main.(Entry.call_requested("model", %{}))
      |> main.(Entry.call_finished(19, :ok, "both at once"))
      |> main.(Entry.call_requested("fork", %{}))
      |> main.(Entry.call_requested("fork", %{}))
      |> LinesTape.branch("21", 22)
      |> LinesTape.branch("22", 22)
      |> LinesTape.add("21", Entry.input_received(nil, "the first"))
      |> LinesTape.add("22", Entry.input_received(nil, "the second"))

    tape =
      Enum.reduce(35..49, tape, fn position, tape ->
        line = if rem(position, 2) == 1, do: "21", else: "22"
        LinesTape.add(tape, line, Entry.custom("work", position))
      end)

    tape
    |> LinesTape.add("21", Entry.run_finished(:done))
    |> main.(Entry.call_finished(21, :ok, "found it"))
  end

  describe "a Tape with three lines" do
    setup context do
      tape = table()

      %{
        lines: tape,
        tape: memory(start_supervised!(Memory, id: :lines), context.id, LinesTape.entries(tape))
      }
    end

    test "has the positions and numbers of the table", %{lines: lines, tape: tape} do
      {:ok, entries} = Tape.read(tape)
      {numbered, _lines} = Lines.fill(%Lines{}, entries)
      at = &Enum.at(numbered, &1 - 1)

      assert Enum.map(23..27, &{at.(&1).branch, at.(&1).number, at.(&1).type}) == [
               {"21", 23, :branched},
               {"21", 24, :stop_requested},
               {"21", 25, :call_finished},
               {"21", 26, :call_finished},
               {"21", 27, :run_finished}
             ]

      assert Enum.map(28..32, &{at.(&1).branch, at.(&1).number}) == Enum.map(23..27, &{"22", &1})
      assert {at.(33).number, at.(34).number} == {28, 28}
      assert {at.(51).branch, at.(51).number} == {nil, 23}
      assert lines.numbers[51] == 23
    end

    test "has a Session for each line", %{tape: tape, id: id} do
      {0, main} = load(tape, initial(id))
      assert %{run: %{started_at: 1}, position: 51} = main.session
      assert %{21 => %{outcome: :ok}, 22 => %{outcome: nil}} = main.session.calls
      assert Enum.map(seen(main), &elem(&1, 0)) == Enum.concat(1..22, [51])
      assert Enum.map(seen(main), &elem(&1, 1)) == Enum.to_list(1..23)

      {0, first} = load(tape, initial(id, "21"))
      assert %{run: nil, branch: "21", calls: calls} = first.session
      assert calls == %{}
      expected = Enum.concat([1..22, 23..27, [33], Enum.to_list(35..49//2), [50]])
      assert Enum.map(seen(first), &elem(&1, 0)) == expected
      assert Enum.map(seen(first), &elem(&1, 1)) == Enum.to_list(1..length(expected))

      {0, second} = load(tape, initial(id, "22"))
      assert %{run: %{started_at: 28}, calls: calls} = second.session
      assert calls == %{}
      expected = Enum.concat([1..22, 28..32, [34], Enum.to_list(36..48//2)])
      assert Enum.map(seen(second), &elem(&1, 0)) == expected
      assert Enum.map(seen(second), &elem(&1, 1)) == Enum.to_list(1..length(expected))

      # What any line has received counts for all of them.
      assert second.session.ids == main.session.ids
    end
  end

  test "a Session goes on after the lines on its Tape", context do
    :ok = Tape.append(context.tape, 0, LinesTape.entries(table()))

    agent = start(context)
    :ok = send_and_wait(agent, "m2", "and?")
    # A subscriber that starts in the middle.
    :ok = Shifu.subscribe(agent, 50)

    # The list of plugins comes first, then the input.
    assert_receive {:shifu, _, {:entry, %{position: 50, number: 37, branch: "21"}}}
    assert_receive {:shifu, _, {:entry, %{position: 51, number: 23, branch: nil}}}
    assert_receive {:shifu, _, {:entry, %{position: 52, number: 24, type: :configured}}}
    # The call that the main line was waiting for has no worker.
    assert_receive {:shifu, _, {:entry, %{position: 53, number: 25, data: %{call_id: 22}}}}
    assert_receive {:shifu, _, {:entry, %{position: 54, number: 26, type: :input_received}}}
    assert %{position: 54, run: %{started_at: 1}} = Shifu.status(agent)
  end

  test "a Tape in a file from before there were branches opens as one line", context do
    dir = Path.join("tmp", context.id |> :erlang.phash2() |> Integer.to_string())
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    tape = Tape.new("s_1", {Jsonl, dir: dir})

    # As they were written, without the two fields.
    old =
      [Entry.input_received("m1", "hi"), Entry.call_requested("work", %{})]
      |> Enum.with_index(1)
      |> Enum.map(fn {entry, at} ->
        Map.drop(Entry.put_position(entry, at, @at), [:branch, :number])
      end)

    :ok = Log.append(Path.join(dir, "s_1.jsonl"), 0, old)
    refute File.read!(Path.join(dir, "s_1.jsonl")) =~ "branch"

    assert {:ok, [%{branch: nil, number: nil}, %{branch: nil}]} = Tape.read(tape)
    {0, state} = load(tape, initial("s_1"))
    assert seen(state) == [{1, 1}, {2, 2}]
    assert %{2 => %{tool: "work"}} = state.session.calls
  end

  test "an entry of a branch is written with its line, and read back with it", context do
    dir = Path.join("tmp", context.id |> :erlang.phash2() |> Integer.to_string())
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    tape = Tape.new("s_1", {Jsonl, dir: dir})
    entry = Entry.put_position(Entry.branched(0, nil), 1, @at)

    :ok = Tape.append(tape, 0, [%{entry | branch: "21/25", number: 1}])

    assert File.read!(Path.join(dir, "s_1.jsonl")) =~ ~s("branch":"21/25")
    assert {:ok, [%{branch: "21/25", number: nil}]} = Tape.read(tape)
  end

  test "an adapter that leaves the line out has it filled in", context do
    old = Tape.new(context.id, {Old, server: start_supervised!(Memory, id: :old)})
    :ok = Tape.append(old, 0, [Entry.put_position(Entry.custom("n", 1), 1, @at)])
    assert {:ok, [%Entry{branch: nil, number: nil}]} = Tape.read(old)
    assert Tape.load_snapshot(old, 1) == {:ok, nil}
  end

  test "an ID under which a line was rewound counts as received" do
    entry = Entry.put_position(Entry.branched(0, "r1"), 1, @at)
    session = Shifu.Session.record(Shifu.Session.new("s_1"), entry)
    assert Shifu.Session.find_duplicate(session, Entry.branched(0, "r1")) == 1
  end

  test "what was read for a subscriber waits if nobody can number it", context do
    agent = start(context)
    :ok = send_and_wait(agent, "m1", "hi")
    _state = rest(context)
    test = self()

    FaultyTape.break(context.faults, :read, fn _id, _from, _opts ->
      send(test, {:reading, self()})

      receive do
        :go -> :ok
      end
    end)

    subscriber = Task.async(fn -> subscribe_and_wait(agent, test) end)
    assert_receive {:reading, writer}
    # The index is forgotten while the read goes on.
    :ok = GenServer.cast(pid(context), {:not_the_end, 99})
    send(writer, :go)
    assert_receive :subscribed
    refute_received {:got, _entry}

    crash_branch(context)
    assert Task.await(subscriber) == 1
  end

  # The number of the first entry it gets.
  defp subscribe_and_wait(agent, test) do
    :ok = Shifu.subscribe(agent)
    send(test, :subscribed)

    receive do
      {:shifu, _id, {:entry, entry}} -> entry.number
    end
  end

  describe "a snapshot" do
    # Inputs at 1 and 2, then the main line goes on from 1.
    defp rewound do
      LinesTape.new()
      |> LinesTape.add(nil, Entry.input_received("m1", "one"))
      |> LinesTape.add(nil, Entry.input_received("m2", "two"))
      |> LinesTape.branch(nil, 1)
    end

    defp with_snapshots(adapter, context, at) do
      server = start_supervised!(Memory, id: {:snapshots, adapter})
      tape = Tape.new(context.id, {adapter, server: server})
      entries = LinesTape.entries(rewound())

      for position <- at, reduce: 0 do
        written ->
          :ok = Tape.append(tape, written, Enum.slice(entries, written, position - written))
          {^position, state} = load_after(tape, initial(context.id))
          :ok = Storage.save_snapshot(tape, state)
          position
      end

      rest = Enum.drop(entries, List.last(at))
      :ok = Tape.append(tape, List.last(at), rest)
      {tape, length(entries)}
    end

    defp load_after(tape, initial) do
      {_start, state} = load(tape, initial)
      {state.session.position, state}
    end

    test "that isn't on the path gives way to an earlier one", context do
      {tape, length} = with_snapshots(Memory, context, [1, 2])
      assert {1, state} = load(tape, initial(context.id))
      assert state.session.position == length
      assert seen(state) == [{1, 1}, {3, 3}, {4, 4}, {5, 5}]
    end

    test "is left out without an earlier one", context do
      {tape, _length} = with_snapshots(Memory, context, [2])
      assert {0, state} = load(tape, initial(context.id))
      assert seen(state) == [{1, 1}, {3, 3}, {4, 4}, {5, 5}]
    end

    test "on the path is used, also by an adapter from before", context do
      {tape, _length} = with_snapshots(Old, context, [1])
      assert {1, _state} = load(tape, initial(context.id))
    end

    test "that such an adapter has and that isn't on the path is left out", context do
      {tape, _length} = with_snapshots(Old, context, [1, 2])
      assert {0, _state} = load(tape, initial(context.id))
    end

    test "that can't be asked for leaves the Tape to be read from the start", context do
      {tape, _length} = with_snapshots(Memory, context, [1, 2])
      %{adapter: Memory, opts: opts} = tape
      faults = context.faults
      tape = %{tape | adapter: FaultyTape, opts: [faults: faults] ++ opts}
      FaultyTape.break(faults, :load_snapshot, :error)

      assert {0, _state} = load(tape, initial(context.id))
    end
  end

  test "a rewind far back, and opening after it, don't try every later snapshot", context do
    server = start_supervised!(Memory, id: :far)
    kept = start_supervised!(%{id: :kept, start: {Agent, :start_link, [fn -> [] end]}})
    reads = :counters.new(1, [])
    storage = {Keeping, server: server, kept: kept, reads: reads}
    opts = [id: context.id, tape: storage, plugins: [Done], snapshot_every: 4]

    {:ok, agent} = Shifu.start_session(opts)
    for n <- 1..100, do: :ok = send_and_wait(agent, n, "hi")
    await(fn -> match?(%{run: nil}, Shifu.status(agent)) end)
    assert Agent.get(kept, &length/1) > 40

    :counters.put(reads, 1, 0)
    :ok = Shifu.rewind(agent, "back", 3)
    assert :counters.get(reads, 1) < 10

    :ok = Shifu.close_session(context.id)
    :counters.put(reads, 1, 0)
    {:ok, agent} = Shifu.start_session(opts)
    await(fn -> match?(%{state: :ready, behind: 0}, Shifu.status(agent)) end)
    assert :counters.get(reads, 1) < 10
  end

  test "a list of plugins is that of the path", context do
    list = &%{plugins: [{&1, []}], tools: %{}, branches: %{}, given: nil}

    tape =
      LinesTape.new()
      |> LinesTape.add(nil, Entry.configured(list.(One)))
      |> LinesTape.add(nil, Entry.custom("n", 1))
      |> LinesTape.add(nil, Entry.configured(list.(Two)))
      |> LinesTape.branch(nil, 2)

    :ok = Tape.append(context.tape, 0, LinesTape.entries(tape))
    assert Storage.configured(context.tape, fn -> :ok end) == {:ok, list.(One), 4}
  end

  test "replay from the start and from every snapshot comes to the same", context do
    seed = ExUnit.configuration()[:seed]
    :rand.seed(:exsss, seed)
    server = start_supervised!(Memory, id: :random)

    for number <- 1..1_000 do
      check(
        LinesTape.random(5 + :rand.uniform(30)),
        server,
        "#{context.id} #{number}",
        "seed #{seed}, Tape #{number}"
      )
    end
  end

  defp check(model, server, id, message) do
    entries = LinesTape.entries(model)
    whole = memory(server, id, entries)

    replayed =
      Map.new(Map.keys(model.tips), fn branch ->
        {0, state} = load(whole, initial(id, branch))
        tip = LinesTape.tip(model, branch)
        expected = for at <- LinesTape.path(model, tip), do: {at, model.numbers[at]}
        assert seen(state) == expected, "#{message}, line #{inspect(branch)}"
        {branch, state.session}
      end)

    {_numbered, lines} = Lines.fill(%Lines{}, entries)

    for _pair <- 1..10 do
      [one, other] = for _side <- 1..2, do: :rand.uniform(length(entries) + 1) - 1
      path = LinesTape.path(model, other)
      shared = Enum.filter(LinesTape.path(model, one), &(&1 in path))

      assert Lines.common(Lines.path(lines, one), Lines.path(lines, other)) ==
               Enum.max(shared, fn -> 0 end),
             "#{message}, what #{one} and #{other} have in common"
    end

    for at <- Enum.take_random(1..length(entries), 4),
        do: check_snapshot(model, server, id, at, replayed, message)
  end

  # The main line as it was at `at`, with a snapshot of that, for every line.
  defp check_snapshot(model, server, id, at, replayed, message) do
    entries = LinesTape.entries(model)
    short = memory(server, "#{id} to #{at}", Enum.take(entries, at))
    {_from, state} = load(short, initial("#{id} to #{at}"))
    taken = LinesTape.tip(%{model | tips: main_tip(entries, at)}, nil)
    snapshot_id = "#{id} with #{at}"
    one = memory(server, snapshot_id, entries)
    :ok = Storage.save_snapshot(one, put_in(state.session.id, snapshot_id))

    for branch <- Map.keys(model.tips) do
      path = LinesTape.path(model, LinesTape.tip(model, branch))
      usable? = Enum.filter(path, &(&1 <= at)) == LinesTape.path(model, taken)
      {from, again} = load(one, initial(snapshot_id, branch))
      context = "#{message}, line #{inspect(branch)}, snapshot at #{at}"

      assert from == if(usable?, do: at, else: 0), context
      assert %{again.session | id: id} == replayed[branch], context
    end
  end

  defp main_tip(entries, at) do
    case entries |> Enum.take(at) |> Enum.filter(&(&1.branch == nil)) |> List.last() do
      nil -> %{}
      entry -> %{nil => entry.position}
    end
  end

  test "a plugin can't propose where a line goes on from", context do
    agent = start(context, plugins: [Branches])
    :ok = Shifu.subscribe(agent)
    :ok = send_and_wait(agent, "m1", "hi")

    assert_receive {:shifu, _, {:notice, {:invalid_proposal, Branches, :only_the_kernel, _}}}
    refute Enum.any?(entries(context), &(&1.type == :branched))
  end
end
