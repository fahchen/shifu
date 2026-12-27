defmodule Shifu.EntryTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry

  doctest Shifu.Entry

  @list %{plugins: [], tools: %{}, branches: %{}, given: nil}

  test "every type has a constructor, and none of them fills in a position" do
    entries = [
      Entry.input_received("m1", "hi"),
      Entry.call_requested("model", %{}),
      Entry.call_deferred(2),
      Entry.call_finished(2, :ok, "done"),
      Entry.stop_requested(:run, "s1"),
      Entry.run_finished(:done),
      Entry.assigned(%{mode: :plan}),
      Entry.custom("paused", nil),
      Entry.configured(@list),
      Entry.branched(0, "r1")
    ]

    assert Enum.map(entries, & &1.type) == Entry.types()
    assert Enum.all?(entries, &match?(%Entry{position: nil, written_at: nil}, &1))
    # An older Shifu has to refuse the Tape for the list of plugins.
    assert Enum.map(entries, & &1.version) == [1, 1, 1, 1, 1, 1, 1, 1, 2, 2]
  end

  test "every type has metadata" do
    meta = %{user: "U7"}

    entries = [
      Entry.input_received("m1", "hi", meta),
      Entry.call_requested("model", %{}, user: "U7"),
      Entry.call_deferred(2, meta),
      Entry.call_finished(2, :ok, "done", meta),
      Entry.stop_requested(:run, "s1", meta),
      Entry.run_finished(:done, meta),
      Entry.assigned(%{mode: :plan}, meta: meta),
      Entry.custom("paused", nil, meta: meta),
      Entry.configured(@list),
      Entry.branched(0, "r1")
    ]

    assert Enum.map(entries, & &1.type) == Entry.types()
    # Only the kernel writes the last two, and here with no metadata.
    {others, own} = Enum.split(entries, -2)
    assert Enum.all?(others, &(&1.data.meta == meta))
    assert Enum.map(own, & &1.data.meta) == [%{}, %{}]
  end

  test "a call without a source or metadata" do
    assert Entry.call_requested("lint", %{}).data ==
             %{tool: "lint", args: %{}, background: nil, source: nil, meta: %{}}
  end

  test "a call that says whether it is in the background, which isn't metadata" do
    data = Entry.call_requested("lint", %{}, background: true, wake: false).data
    assert %{background: true, meta: %{wake: false}} = data
    refute is_map_key(data.meta, :background)
  end

  test "a call can only end in a known outcome" do
    assert_raise FunctionClauseError, fn ->
      Enum.map([:interrupted], &Entry.call_finished(2, &1, nil))
    end
  end

  test "a stop without an ID, for a single call" do
    assert Entry.stop_requested(4).data == %{stop_id: nil, target: 4, meta: %{}}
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
             beside: nil,
             meta: %{}
           }
  end

  test "writing replaces a forged position" do
    at = ~U[2026-12-23 12:30:00Z]
    forged = %{Entry.run_finished(:done) | position: 99, written_at: :mine}

    assert %Entry{position: 4, written_at: ^at} = Entry.put_position(forged, 4, at)
  end
end
