defmodule Shifu.Kernel.StorageTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.ModelRewind
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.PluginCrash
  alias Shifu.SetupHelper
  alias Shifu.Tape

  defmodule Watcher do
    use Shifu.Scripted, only: [:apply_entry]
  end

  @at ~U[2026-12-23 12:30:00Z]

  setup do
    faults = start_supervised!(FaultyTape)
    server = start_supervised!(Tape.Memory)
    %{faults: faults, tape: Tape.new("s_1", {FaultyTape, server: server, faults: faults})}
  end

  defp initial(opts \\ [], id \\ "s_1") do
    {:ok, setup} = SetupHelper.new(id: id, plugins: [{Watcher, opts}], tools: %{})
    setup.state
  end

  defp force(state, entry) do
    {:ok, draft} = state |> Draft.new(@at, &Callback.call/4) |> Draft.put(entry)
    draft
  end

  defp write(tape, state, entry) do
    draft = force(state, entry)
    :ok = Storage.append(tape, "main", state.session.number, Draft.entries(draft))
    draft.state
  end

  # Two inputs on the Tape, and the snapshot as of the first one.
  defp with_snapshot(tape, state) do
    first = write(tape, state, Entry.input_received("m1", "hi"))
    :ok = Storage.save_snapshot(tape, first)
    write(tape, first, Entry.input_received("m2", "hi"))
  end

  # How many entries were applied, instead of taken from the snapshot.
  defp replayed(tape, state) do
    {:ok, state, entries, last} = Storage.load(tape, state)
    {:ok, draft} = state |> Draft.new(@at, &Callback.call/4) |> Draft.catch_up(entries)
    assert draft.state.session.number == last
    {length(entries), draft.state}
  end

  # As if a process with the storage didn't answer in time.
  defp too_late(id, line, expected, entries, _opts) do
    request = {:append, id, line, expected, entries}
    exit({:timeout, {GenServer, :call, [:storage, request, 5000]}})
  end

  test "an error doesn't tell what was to be written", %{tape: tape, faults: faults} do
    draft = force(initial(), Entry.input_received("m1", "secret"))
    FaultyTape.break(faults, :append, &too_late/5)

    assert Storage.append(tape, "main", 0, Draft.entries(draft)) ==
             {:error, {:exit, {:timeout, {GenServer, :call, 3}}}}
  end

  test "the log says where an adapter broke, without what was to be written", context do
    %{tape: tape, faults: faults} = context
    draft = force(initial(), Entry.input_received("m1", "whisper"))
    # Called with an entry, so the arguments are in the stacktrace.
    FaultyTape.break(faults, :append, fn _id, _line, _expected, [entry], _opts ->
      List.first(entry)
    end)

    log =
      capture_log(fn ->
        assert {:error, {:error, :function_clause}} =
                 Storage.append(tape, "main", 0, Draft.entries(draft))
      end)

    assert log =~ "the storage of #{tape.session_id} broke: ** (FunctionClauseError)"
    assert log =~ "List.first/2"
    assert log =~ "storage_test.exs"
    refute log =~ "whisper"
  end

  test "an empty Tape gives the initial state", %{tape: tape} do
    assert replayed(tape, initial()) == {0, initial()}
  end

  test "a snapshot saves reading what it covers", %{tape: tape} do
    state = with_snapshot(tape, initial(level: 1))
    assert replayed(tape, initial(level: 1)) == {1, state}
  end

  test "a snapshot of another configuration or Session doesn't count", %{tape: tape} do
    with_snapshot(tape, initial(level: 1))
    assert {2, _state} = replayed(tape, initial(level: 2))
    assert {2, _state} = replayed(tape, initial([level: 1], "s_2"))
    assert {2, _state} = replayed(tape, initial(level: 1, as: :other))

    :ok = Tape.save_snapshot(tape, "main", %{format: 0, number: 2})
    assert {2, _state} = replayed(tape, initial(level: 1))
  end

  test "a snapshot that can't be read doesn't matter", %{tape: tape, faults: faults} do
    state = with_snapshot(tape, initial())

    for fault <- [:error, :exit] do
      FaultyTape.break(faults, :load_snapshot, fault)

      assert capture_log(fn -> assert replayed(tape, initial()) == {2, state} end) =~
               "can't use the snapshot of s_1"
    end
  end

  test "a snapshot ahead of the Tape doesn't count", %{tape: tape} do
    state = write(tape, initial(), Entry.input_received("m1", "hi"))
    ahead = force(state, Entry.input_received("m2", "lost")).state
    :ok = Storage.save_snapshot(tape, ahead)

    assert replayed(tape, initial()) == {1, state}
    assert {:ok, nil, false} = Storage.plugin_list(tape, "main")
  end

  test "nothing is stored once a plugin is skipped", %{tape: tape} do
    [plugin] = initial().config.plugins
    crash = %PluginCrash{plugin: PluginConfig.id(plugin), callback: :apply_entry, reason: :oops}
    skipped = State.skip(initial(), crash)
    state = force(skipped, Entry.input_received("m1", "hi")).state

    assert Storage.save_snapshot(tape, state) == :ok
    assert Tape.load_snapshot(tape, "main") == {:ok, nil}
  end

  test "an adapter that breaks is an error", %{tape: tape, faults: faults} do
    FaultyTape.break(faults, :read, :error)
    assert Storage.load(tape, initial()) == {:error, :broken}

    FaultyTape.break(faults, :append, :lost_answer)
    entry = Entry.put_position(Entry.input_received("m1", "hi"), {"main", 1}, @at)
    assert Storage.append(tape, "main", 0, [entry]) == {:error, {:exit, :timeout}}
    assert Storage.read(tape, %{}) == {:ok, [entry]}
  end

  test "the list of plugins is read from a snapshot, unless it can't be told what is in that",
       context do
    %{tape: tape} = context
    list = %{plugins: [{Watcher, []}], tools: %{}, forks: %{}, given: nil}
    state = write(tape, initial(), Entry.plugins_changed(list))
    :ok = Storage.save_snapshot(tape, state)
    # Whatever the snapshot was made with.
    assert Storage.plugin_list(tape, "main") == {:ok, list, false}

    _later = write(tape, state, Entry.plugins_changed(%{list | plugins: []}))
    assert Storage.plugin_list(tape, "main") == {:ok, %{list | plugins: []}, false}

    for snapshot <- [%{format: 0, number: 2}, :nothing_known] do
      FaultyTape.break(
        context.faults,
        :load_snapshot,
        {:instead, fn _id, _line, _at_most, _opts -> {:ok, snapshot} end}
      )

      assert Storage.plugin_list(tape, "main") == {:ok, %{list | plugins: []}, false}
    end
  end

  describe "the state at a position" do
    # A fork that goes on from the first input, with an own one, and a snapshot of the main
    # line as of its second one, which the fork hasn't.
    setup %{tape: tape} do
      state = write(tape, initial(), Entry.input_received("m1", "hi"))
      state = write(tape, state, Entry.fork_requested(%{text: "go", from: nil}, []))
      :ok = Storage.save_snapshot(tape, state)

      fork =
        for {entry, number} <-
              Enum.with_index(
                [Entry.fork_started({"main", 1}), Entry.input_received("f1", "hi")],
                1
              ),
            do: Entry.put_position(entry, {"2", number}, @at)

      :ok = Storage.append(tape, "2", 0, fork)
      :ok
    end

    test "is that of the path that ends there, on any line", %{tape: tape} do
      for {to, path} <- [
            {{"main", 0}, []},
            {{"main", 1}, [{"main", 1, 1}]},
            {{"2", 2}, [{"2", 1, 2}, {"main", 1, 1}]},
            {nil, [{"main", 1, 2}]}
          ] do
        assert {:ok, state, steps, 2} = Storage.load(tape, initial(), to)
        # The numbers that come after it are taken all the same.
        state = Enum.reduce(steps, state, &State.record(&2, &1))
        assert %{line: "main", number: 2, path: ^path} = state.session
      end
    end
  end

  describe "the last input that a rewind goes back to" do
    defp on_tape(tape, line, entries) do
      written =
        for {entry, number} <- Enum.with_index(entries, 1),
            do: Entry.put_position(entry, {line, number}, @at)

      :ok = Storage.append(tape, line, 0, written)
    end

    defp last_input(tape, line) do
      initial = put_in(initial().session.line, line)
      {:ok, state, steps, _last} = Storage.load(tape, initial)
      state = Enum.reduce(steps, state, &State.record(&2, &1))
      ModelRewind.target(%{tape: tape, initial: initial}, state, {:rewind, :last_input, "again"})
    end

    test "ignores texts that rewinds have left", %{tape: tape} do
      on_tape(tape, "main", [
        Entry.call_requested("work", %{}),
        Entry.input_received("m1", "hi"),
        Entry.call_requested("model", %{}),
        Entry.input_received("m2", "wait"),
        Entry.call_finished({"main", 3}, :ok, "asks for two tools"),
        Entry.call_requested("rewind", %{}, source: {{"main", 5}, 1}),
        Entry.call_requested("rewind", %{}, source: {:app, "a"}),
        # What a rewind has left is none.
        Entry.input_received({:rewind, {"main", 6}}, "went back", source: "rewind")
      ])

      assert {:ok, %{from: {"main", 4}}} = last_input(tape, "main")
    end

    test "is on its own path", %{tape: tape} do
      on_tape(tape, "main", [
        Entry.input_received("m1", "hi"),
        Entry.fork_requested(%{text: "go", from: nil}, []),
        Entry.input_received("m2", "hi")
      ])

      on_tape(tape, "2", [
        Entry.fork_started({"main", 1}),
        Entry.call_requested("rewind", %{}, [])
      ])

      assert {:ok, %{from: {"main", 1}}} = last_input(tape, "2")
    end

    test "may be none", %{tape: tape} do
      on_tape(tape, "main", [Entry.call_requested("rewind", %{}, [])])
      assert last_input(tape, "main") == {:error, :no_input}
    end
  end

  test "entries that can't be read are an error, with a snapshot and without", context do
    %{tape: tape, faults: faults} = context
    error = {:error, {:corrupt, {"main", 1}}}
    corrupt = fn _id, seen, _opts -> {:ok, %{"main" => [gap(Map.get(seen, "main", 0))]}} end

    for prepare <- [fn -> :ok end, fn -> with_snapshot(tape, initial()) end] do
      prepare.()

      for ask <- [&Storage.load(&1, initial()), &Storage.plugin_list(&1, "main")] do
        FaultyTape.break(faults, :read, {:instead, corrupt})
        assert ask.(tape) == error
      end

      FaultyTape.break(faults, :read, {:instead, corrupt})
      assert Storage.target(tape, initial(), {"main", 2}) == error
      FaultyTape.break(faults, :read, {:instead, corrupt})
      assert Storage.call_state(tape, initial(), {"main", 2}) == error
      FaultyTape.break(faults, :read, {:instead, corrupt})
      assert Storage.read(tape, %{}) == error
    end
  end

  # An entry that is one too far.
  defp gap(last),
    do: Entry.put_position(Entry.run_finished({"main", 1}, :completed), {"main", last + 2}, @at)

  test "a group that somebody else got ahead of isn't written", %{tape: tape, faults: faults} do
    entry = fn id -> Entry.put_position(Entry.input_received(id, "hi"), {"main", 1}, @at) end

    FaultyTape.break(faults, :append, fn id, line, expected, _entries, opts ->
      FaultyTape.append(id, line, expected, [entry.("other")], opts)
    end)

    assert Storage.append(tape, "main", 0, [entry.("m1")]) == {:error, :conflict}
    assert Storage.read(tape, %{}) == {:ok, [entry.("other")]}
  end
end
