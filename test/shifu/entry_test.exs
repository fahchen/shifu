defmodule Shifu.EntryTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry

  doctest Shifu.Entry

  test "every type has a constructor, and none of them fills in a position" do
    entries = [
      Entry.input_received("m1", "hi"),
      Entry.call_requested("model", %{}),
      Entry.call_deferred(2),
      Entry.call_finished(2, :ok, "done"),
      Entry.stop_requested(:run, "s1"),
      Entry.run_finished(:done),
      Entry.custom("paused", nil)
    ]

    assert Enum.map(entries, & &1.type) == Entry.types()

    assert Enum.all?(
             entries,
             &match?(%Entry{position: nil, written_at: nil, mark: nil, version: 1}, &1)
           )
  end

  test "a call without a source or metadata" do
    assert Entry.call_requested("lint", %{}).data ==
             %{tool: "lint", args: %{}, source: nil, meta: %{}}
  end

  test "a call can only end in a known outcome" do
    assert_raise FunctionClauseError, fn ->
      Enum.map([:interrupted], &Entry.call_finished(2, &1, nil))
    end
  end

  test "a stop without an ID, for a single call" do
    assert Entry.stop_requested(4).data == %{stop_id: nil, target: 4}
    assert_raise FunctionClauseError, fn -> Enum.map([:session], &Entry.stop_requested/1) end
  end

  test "a custom entry carries its own ID and format version, but not who wrote it" do
    entry = Entry.custom("approved", %{source: {3, 1}}, entry_id: "a1", version: 2)

    assert entry.version == 2

    assert entry.data == %{
             entry_id: "a1",
             by: nil,
             name: "approved",
             data: %{source: {3, 1}},
             beside: nil
           }
  end

  test "writing replaces a forged position and drops the mark" do
    at = ~U[2026-12-23 12:30:00Z]
    forged = %{Entry.run_finished(:done) | position: 99, written_at: :mine, mark: make_ref()}

    assert %Entry{position: 4, written_at: ^at, mark: nil} = Entry.put_position(forged, 4, at)
  end

  test "the mark doesn't show up when an entry is inspected" do
    refute inspect(Entry.run_finished(:done)) =~ "mark"
  end
end
