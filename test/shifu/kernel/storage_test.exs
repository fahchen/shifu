defmodule Shifu.Kernel.StorageTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.Storage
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
    {:ok, setup} = Setup.new(id: id, plugins: [{Watcher, opts}], tools: %{})
    setup.state
  end

  defp force(state, entry) do
    {:ok, draft} = state |> Draft.new(@at) |> Draft.put(entry)
    draft
  end

  defp write(tape, state, entry) do
    draft = force(state, entry)
    :ok = Storage.append(tape, state.session.position, Draft.entries(draft))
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
    {:ok, state, entries} = Storage.load(tape, state)
    {:ok, draft} = state |> Draft.new(@at) |> Draft.catch_up(entries)
    {length(entries), draft.state}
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

    :ok = Tape.save_snapshot(tape, %{format: 0})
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
  end

  test "nothing is stored once a plugin is skipped", %{tape: tape} do
    state = initial(on_crash: :skip, apply_entry: fn _session, _entry -> raise "oops" end)
    broken = force(state, Entry.input_received("m1", "hi")).state

    assert Storage.save_snapshot(tape, broken) == :ok
    assert Tape.load_snapshot(tape) == {:ok, nil}
  end

  test "a Session as it was needs every plugin", %{tape: tape} do
    first = write(tape, initial(), Entry.input_received("m1", "hi"))
    write(tape, first, Entry.input_received("m2", "hi"))
    assert Storage.session_at(tape, initial(), 1, @at) == {:ok, first.session}

    broken = [apply_entry: fn _session, _entry -> raise "oops" end]
    assert {:crash, %{plugin: Watcher}} = Storage.session_at(tape, initial(broken), 1, @at)

    assert {:ok, _session} =
             Storage.session_at(tape, initial([on_crash: :skip] ++ broken), 1, @at)
  end

  test "an adapter that breaks is an error", %{tape: tape, faults: faults} do
    FaultyTape.break(faults, :read, :error)
    assert Storage.load(tape, initial()) == {:error, :broken}

    FaultyTape.break(faults, :append, :lost_answer)
    entry = Entry.put_position(Entry.input_received("m1", "hi"), 1, @at)
    assert Storage.append(tape, 0, [entry]) == {:error, {:exit, :timeout}}
    assert Storage.read(tape, 1) == {:ok, [entry]}
  end

  test "a group that somebody else got ahead of isn't written", %{tape: tape, faults: faults} do
    entry = fn id -> Entry.put_position(Entry.input_received(id, "hi"), 1, @at) end

    FaultyTape.break(faults, :append, fn id, expected, _entries, opts ->
      FaultyTape.append(id, expected, [entry.("other")], opts)
    end)

    assert Storage.append(tape, 0, [entry.("m1")]) == {:error, :conflict}
    assert Storage.read(tape, 1) == {:ok, [entry.("other")]}
  end
end
