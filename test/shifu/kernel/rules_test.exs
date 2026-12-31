defmodule Shifu.Kernel.RulesTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Fold
  alias Shifu.Kernel.Rules

  # Calls 2 and 3 are open, 3 in the background. Call 4 is finished.
  @running [
    Entry.input_received("m1", "hi"),
    Entry.call_requested("tests", %{}),
    Entry.call_requested("server", %{}),
    Entry.call_requested("lint", %{}),
    Entry.call_deferred({"main", 3}),
    Entry.call_finished({"main", 4}, :ok, [])
  ]

  defp session(more \\ []), do: [] |> Fold.new() |> Fold.apply_entries([], @running ++ more)

  test "the same ID is only written once" do
    assert Rules.check(session(), Entry.input_received("m1", "again")) ==
             {:error, {:duplicate, {"main", 1}}}

    assert Rules.check(session(), Entry.input_received("m2", "hi")) == :ok
    assert Rules.check(session(), Entry.custom_recorded("paused", nil, entry_id: "m1")) == :ok
  end

  test "a call has one outcome" do
    assert Rules.check(session(), Entry.call_finished({"main", 2}, :ok, 1)) == :ok
    assert Rules.check(session(), Entry.call_finished({"main", 3}, :ok, 1)) == :ok
    assert Rules.check(session(), Entry.call_finished({"main", 4}, :ok, 1)) == {:error, :not_open}
    assert Rules.check(session(), Entry.call_finished({"main", 9}, :ok, 1)) == {:error, :not_open}
  end

  test "only an open foreground call moves to the background" do
    assert Rules.check(session(), Entry.call_deferred({"main", 2})) == :ok
    assert Rules.check(session(), Entry.call_deferred({"main", 3})) == {:error, :in_background}
    assert Rules.check(session(), Entry.call_deferred({"main", 4})) == {:error, :not_open}

    stopped = session([Entry.stop_requested({"main", 2})])
    assert Rules.check(stopped, Entry.call_deferred({"main", 2})) == {:error, :stopping}
  end

  test "one call can be stopped once, the Run any time" do
    assert Rules.check(session(), Entry.stop_requested({"main", 2})) == :ok
    assert Rules.check(session(), Entry.stop_requested({"main", 3})) == :ok
    assert Rules.check(session(), Entry.stop_requested({"main", 4})) == {:error, :not_open}

    stopped = session([Entry.stop_requested(:run, "s1")])
    assert Rules.check(stopped, Entry.stop_requested({"main", 2})) == {:error, :stopping}
    assert Rules.check(stopped, Entry.stop_requested({"main", 3})) == :ok
    assert Rules.check(stopped, Entry.stop_requested(:run, "s2")) == :ok

    assert Rules.check(stopped, Entry.stop_requested(:run, "s1")) ==
             {:error, {:duplicate, {"main", 7}}}
  end

  test "a Run that is being stopped takes no new calls and no moves" do
    stopping = session([Entry.stop_requested(:run)])

    assert Rules.check(stopping, Entry.call_requested("lint", %{})) == {:error, :stopping}
    assert Rules.check(stopping, Entry.call_deferred({"main", 2})) == {:error, :stopping}
    assert Rules.check(stopping, Entry.input_received("m2", "hi")) == :ok
  end

  test "a Run ends once its foreground calls are finished" do
    assert Rules.check(session(), Entry.run_finished(:done)) == {:error, :busy}

    idle = session([Entry.call_finished({"main", 2}, :ok, 1)])
    assert Rules.check(idle, Entry.run_finished(:done)) == :ok

    ended = session([Entry.call_finished({"main", 2}, :ok, 1), Entry.run_finished(:done)])
    assert Rules.check(ended, Entry.run_finished(:done)) == {:error, :no_run}
  end

  test "an entry needs exactly the data of its type" do
    assert Enum.all?(@running, &Rules.well_formed?/1)
    assert Rules.well_formed?(Entry.stop_requested({"main", 2}))
    assert Rules.well_formed?(Entry.run_finished(:done))

    custom = Entry.custom_recorded("paused", nil)
    assert Rules.well_formed?(custom)

    assert Rules.well_formed?(Entry.assigns_changed(mode: :plan))
    refute Rules.well_formed?(put_in(Entry.assigns_changed(%{}).data.assigns, mode: :plan))

    refute Rules.well_formed?(%{custom | data: %{name: "paused"}})
    refute Rules.well_formed?(%{custom | data: nil})
    refute Rules.well_formed?(%{custom | type: :unknown})

    for entry <- [Entry.call_requested("lint", 1), Entry.input_received("m1", "hi"), custom] do
      refute Rules.well_formed?(put_in(entry.data.meta, nil))
      refute Rules.well_formed?(%{entry | data: Map.delete(entry.data, :meta)})
    end

    call = Entry.call_requested("lint", 1)
    for choice <- [nil, true, false], do: assert(Rules.well_formed?(background(call, choice)))
    for choice <- ["true", :yes, 1], do: refute(Rules.well_formed?(background(call, choice)))
    refute Rules.well_formed?(%{call | data: Map.delete(call.data, :background)})

    assert Rules.well_formed?(%{custom | version: 2})
    refute Rules.well_formed?(%{custom | version: nil})
    refute Rules.well_formed?(%{Entry.run_finished(:done) | version: 2})
    refute Rules.well_formed?(%{Entry.assigns_changed(mode: :plan) | version: 2})

    refute Rules.well_formed?(:entry)
  end

  defp background(call, choice), do: put_in(call.data.background, choice)

  test "content may change, what an entry is may not" do
    call = Entry.call_requested("deploy", %{to: "staging"}, source: {{"main", 3}, 1})

    assert Rules.same_identity?(call, put_in(call.data.args, %{to: "prod"}))
    assert Rules.same_identity?(call, put_in(call.data.meta, %{wake: false}))

    assert Rules.same_identity?(call, background(call, true))

    refute Rules.same_identity?(call, put_in(call.data.tool, "lint"))
    refute Rules.same_identity?(call, put_in(call.data.source, {{"main", 3}, 2}))
    refute Rules.same_identity?(call, %{call | version: 2})
    refute Rules.same_identity?(call, Entry.run_finished(:done))

    assigned = Entry.assigns_changed(mode: :plan)
    assert Rules.same_identity?(assigned, put_in(assigned.data.assigns, %{}))
    refute Rules.same_identity?(assigned, put_in(assigned.data.by, :app))
  end
end
