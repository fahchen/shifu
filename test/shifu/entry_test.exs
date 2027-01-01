defmodule Shifu.EntryTest do
  use ExUnit.Case, async: true

  import Shifu.Entry, only: [is_from: 1, is_position: 1]

  alias Shifu.Entry

  doctest Shifu.Entry

  @call {"main", 2}
  @list %{plugins: [], tools: %{}, forks: %{}, given: nil}

  test "every type has a constructor, and none of them fills in a position" do
    entries = [
      Entry.run_started(:model, true),
      Entry.run_restarted({"main", 1}, :run_crashed),
      Entry.run_finished({"main", 1}, :completed),
      Entry.input_received("m1", "hi"),
      Entry.call_requested("model", %{}),
      Entry.call_deferred(@call),
      Entry.call_awaited(@call),
      Entry.call_finished(@call, :ok, "done"),
      Entry.stop_requested(:run, "s1"),
      Entry.assigns_changed(%{mode: :plan}),
      Entry.custom_recorded("paused", nil),
      Entry.plugins_changed(@list),
      Entry.fork_started({"main", 2}),
      Entry.thread_rewound({"main", 0}, "r1"),
      Entry.fork_reported("2", :ok, "done"),
      Entry.fork_closed(:closed),
      Entry.session_closed()
    ]

    assert Enum.map(entries, & &1.type) == Entry.types()
    assert Enum.all?(entries, &match?(%Entry{line: nil, number: nil, written_at: nil}, &1))
    # That of an application has the version it gives it.
    assert Enum.all?(entries, &(&1.version == if(&1.type == :custom_recorded, do: 1, else: 2)))
    assert Enum.all?(entries, &Entry.known_version?/1)
  end

  test "every type has metadata" do
    meta = %{user: "U7"}

    entries = [
      Entry.run_started(:model, true, meta),
      Entry.run_restarted({"main", 1}, :run_crashed, [], [], meta),
      Entry.run_finished({"main", 1}, :failed, :down, meta),
      Entry.input_received("m1", "hi", meta: meta),
      Entry.call_requested("model", %{}, user: "U7"),
      Entry.call_deferred(@call, meta),
      Entry.call_awaited(@call, meta),
      Entry.call_finished(@call, :ok, "done", meta),
      Entry.stop_requested(:run, "s1", meta),
      Entry.assigns_changed(%{mode: :plan}, meta: meta),
      Entry.custom_recorded("paused", nil, meta: meta),
      Entry.plugins_changed(@list),
      Entry.fork_started({"main", 2}),
      Entry.thread_rewound({"main", 0}, "r1"),
      Entry.fork_reported("2", :ok, "done"),
      Entry.fork_closed(:closed),
      Entry.session_closed()
    ]

    assert Enum.map(entries, & &1.type) == Entry.types()
    # Only the kernel writes the last six, and here with no metadata.
    {others, own} = Enum.split(entries, -6)
    assert Enum.all?(others, &(&1.data.meta == meta))
    assert Enum.map(own, & &1.data.meta) == List.duplicate(%{}, 6)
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
      Enum.map([:interrupted], &Entry.call_finished(@call, &1, nil))
    end
  end

  test "a stop without an ID, for a single call" do
    assert Entry.stop_requested({"main", 4}).data ==
             %{stop_id: nil, target: {"main", 4}, meta: %{}}

    for target <- [:session, 4, {"main", 0}, {"main", nil}, {:main, 4}] do
      assert_raise FunctionClauseError, fn -> Entry.stop_requested(target) end
    end
  end

  test "a custom entry carries its own ID and format version, but not who wrote it" do
    entry =
      Entry.custom_recorded("approved", %{source: {{"main", 3}, 1}}, entry_id: "a1", version: 2)

    assert entry.version == 2

    assert entry.data == %{
             entry_id: "a1",
             by: nil,
             name: "approved",
             data: %{source: {{"main", 3}, 1}},
             beside: nil,
             meta: %{}
           }
  end

  test "writing replaces a forged position" do
    at = ~U[2026-12-23 12:30:00Z]

    forged = %{
      Entry.run_finished({"main", 1}, :completed)
      | line: "2",
        number: 99,
        written_at: :mine
    }

    assert %Entry{line: "main", number: 4, written_at: ^at} =
             written = Entry.put_position(forged, {"main", 4}, at)

    assert Entry.position(written) == {"main", 4}
  end

  test "a position is a line and a number from 1, and a line may also go on from the start" do
    what = fn
      term when is_position(term) -> :position
      term when is_from(term) -> :start
      _other -> :neither
    end

    for position <- [{"main", 1}, {"2/1", 30}], do: assert(what.(position) == :position)
    assert what.({"main", 0}) == :start

    for term <- [3, nil, {"2", 0}, {"main", -1}, {"main", nil}, {:main, 1}, {"main", 1, 1}],
        do: assert(what.(term) == :neither)
  end

  test "what isn't written has no position, and none can be made up" do
    entry = Entry.run_finished({"main", 1}, :completed)
    assert_raise FunctionClauseError, fn -> Enum.map([entry], &Entry.position/1) end

    for position <- [4, {"main", 0}, {nil, 1}, {"main", 1, 1}] do
      assert_raise FunctionClauseError, fn ->
        Entry.put_position(entry, position, ~U[2026-12-23 12:30:00Z])
      end
    end
  end
end
