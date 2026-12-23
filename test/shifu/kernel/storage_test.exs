defmodule Shifu.Kernel.StorageTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Round
  alias Shifu.Kernel.State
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
    {:ok, config} = Config.new([{Watcher, opts}])
    {:ok, state} = State.new(config, id)
    state
  end

  defp write(tape, state, entry) do
    draft = Round.force(state, [entry], @at)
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
    {:ok, draft} = Storage.rebuild(tape, state, @at)
    {length(Draft.entries(draft)), draft.state}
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
    ahead = Round.force(state, [Entry.input_received("m2", "lost")], @at).state
    :ok = Storage.save_snapshot(tape, ahead)

    assert replayed(tape, initial()) == {1, state}
  end

  test "nothing is stored while a plugin is broken", %{tape: tape} do
    state = initial(apply_entry: fn _session, _entry -> raise "oops" end)
    broken = Round.force(state, [Entry.input_received("m1", "hi")], @at).state

    assert Storage.save_snapshot(tape, broken) == :ok
    assert Tape.load_snapshot(tape) == {:ok, nil}
  end

  test "an adapter that breaks is an error", %{tape: tape, faults: faults} do
    FaultyTape.break(faults, :read, :error)
    assert Storage.rebuild(tape, initial(), @at) == {:error, :broken}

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
