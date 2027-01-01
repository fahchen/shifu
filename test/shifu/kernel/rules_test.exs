defmodule Shifu.Kernel.RulesTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Fold
  alias Shifu.Kernel.Rules

  # Calls 3 and 4 are open, 4 in the background. Call 5 is finished.
  @running [
    Entry.run_started(:model, true),
    Entry.input_received("m1", "hi"),
    Entry.call_requested("tests", %{}),
    Entry.call_requested("server", %{}),
    Entry.call_requested("lint", %{}),
    Entry.call_deferred({"main", 4}),
    Entry.call_finished({"main", 5}, :ok, [])
  ]

  defp session(more \\ []), do: [] |> Fold.new() |> Fold.apply_entries([], @running ++ more)

  test "the same ID is only written once" do
    assert Rules.check(session(), Entry.input_received("m1", "again")) ==
             {:error, {:duplicate, {"main", 2}}}

    assert Rules.check(session(), Entry.input_received("m2", "hi")) == :ok
    assert Rules.check(session(), Entry.custom_recorded("paused", nil, entry_id: "m1")) == :ok
  end

  test "a call has one outcome" do
    assert Rules.check(session(), Entry.call_finished({"main", 3}, :ok, 1)) == :ok
    assert Rules.check(session(), Entry.call_finished({"main", 4}, :ok, 1)) == :ok
    assert Rules.check(session(), Entry.call_finished({"main", 5}, :ok, 1)) == {:error, :not_open}

    assert Rules.check(session(), Entry.call_finished({"main", 10}, :ok, 1)) ==
             {:error, :not_open}
  end

  test "only an open foreground call moves to the background" do
    assert Rules.check(session(), Entry.call_deferred({"main", 3})) == :ok
    assert Rules.check(session(), Entry.call_deferred({"main", 4})) == {:error, :in_background}
    assert Rules.check(session(), Entry.call_deferred({"main", 5})) == {:error, :not_open}

    stopped = session([Entry.stop_requested({"main", 3})])
    assert Rules.check(stopped, Entry.call_deferred({"main", 3})) == {:error, :stopping}
  end

  test "only an open background call joins a Run that isn't stopping" do
    entry = Entry.call_awaited({"main", 4})
    assert Rules.check(session(), entry) == :ok
    assert Rules.check(session(), Entry.call_awaited({"main", 3})) == {:error, :in_foreground}
    assert Rules.check(session(), Entry.call_awaited({"main", 5})) == {:error, :not_open}

    stopped = session([Entry.stop_requested({"main", 4})])
    assert Rules.check(stopped, entry) == {:error, :stopping}

    stopping = session([Entry.stop_requested(:run)])
    assert Rules.check(stopping, entry) == {:error, :run_stopping}
    assert Rules.check(stopping, Entry.call_awaited({"main", 3})) == {:error, :stopping}

    idle =
      session([
        Entry.call_finished({"main", 3}, :ok, nil),
        Entry.run_finished({"main", 1}, :completed)
      ])

    assert Rules.check(idle, entry) == {:error, :no_run}
  end

  test "one call can be stopped once, the Run any time" do
    assert Rules.check(session(), Entry.stop_requested({"main", 3})) == :ok
    assert Rules.check(session(), Entry.stop_requested({"main", 4})) == :ok
    assert Rules.check(session(), Entry.stop_requested({"main", 5})) == {:error, :not_open}

    stopped = session([Entry.stop_requested(:run, "s1")])
    assert Rules.check(stopped, Entry.stop_requested({"main", 3})) == {:error, :stopping}
    assert Rules.check(stopped, Entry.stop_requested({"main", 4})) == :ok
    assert Rules.check(stopped, Entry.stop_requested(:run, "s2")) == :ok

    assert Rules.check(stopped, Entry.stop_requested(:run, "s1")) ==
             {:error, {:duplicate, {"main", 8}}}
  end

  test "a Run that is being stopped takes no new calls and no moves" do
    stopping = session([Entry.stop_requested(:run)])

    assert Rules.check(stopping, Entry.call_requested("lint", %{})) == {:error, :stopping}
    assert Rules.check(stopping, Entry.call_deferred({"main", 3})) == {:error, :stopping}
    assert Rules.check(stopping, Entry.input_received("m2", "hi")) == :ok
  end

  test "a Run ends once its foreground calls are finished" do
    assert Rules.check(session(), Entry.run_finished({"main", 1}, :completed)) == {:error, :busy}

    idle = session([Entry.call_finished({"main", 3}, :ok, 1)])
    assert Rules.check(idle, Entry.run_finished({"main", 1}, :completed)) == :ok

    ended =
      session([
        Entry.call_finished({"main", 3}, :ok, 1),
        Entry.run_finished({"main", 1}, :completed)
      ])

    assert Rules.check(ended, Entry.run_finished({"main", 1}, :completed)) == {:error, :no_run}
  end

  test "a Run opens if there is none, and only that one can end" do
    assert Rules.check(session(), Entry.run_started(:call, false)) == {:error, :run_open}

    ended =
      session([
        Entry.call_finished({"main", 3}, :ok, 1),
        Entry.run_finished({"main", 1}, :completed)
      ])

    assert Rules.check(ended, Entry.run_started(:call, false)) == :ok

    next = Fold.apply_entries(ended, [], [Entry.run_started(:call, false)])
    assert Rules.check(next, Entry.run_finished({"main", 1}, :completed)) == {:error, :no_run}
    assert Rules.check(next, Entry.run_finished({"main", 10}, :completed)) == :ok
  end

  test "a call needs a Run, an input doesn't" do
    none = Fold.new([])
    assert Rules.check(none, Entry.call_requested("lint", %{})) == {:error, :no_run}
    assert Rules.check(none, Entry.input_received("m1", "hi")) == :ok
  end

  test "a call from inside of another one goes with that" do
    inside = &Entry.call_requested("lint", %{}, source: {:call, {"main", &1}}, background: &2)
    assert Rules.check(session(), inside.(3, false)) == :ok
    assert Rules.check(session(), inside.(4, true)) == :ok
    assert Rules.check(session(), inside.(4, false)) == {:error, :no_run}
    assert Rules.check(session(), inside.(5, false)) == {:error, :not_open}

    stopping = session([Entry.stop_requested({"main", 3}, "s1")])
    assert Rules.check(stopping, inside.(3, false)) == {:error, :stopping}
  end

  test "only the open Run goes on" do
    restarted = &Entry.run_restarted({"main", &1}, :run_crashed, [])
    assert Rules.check(session(), restarted.(1)) == :ok
    assert Rules.check(session(), restarted.(2)) == {:error, :no_run}
  end

  test "an entry needs exactly the data of its type" do
    assert Enum.all?(@running, &Rules.well_formed?/1)
    assert Rules.well_formed?(Entry.stop_requested({"main", 3}))
    assert Rules.well_formed?(Entry.run_finished({"main", 1}, :completed))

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
    refute Rules.well_formed?(%{Entry.run_finished({"main", 1}, :completed) | version: 1})
    refute Rules.well_formed?(%{Entry.assigns_changed(mode: :plan) | version: 1})

    refute Rules.well_formed?(:entry)
  end

  defp background(call, choice), do: put_in(call.data.background, choice)

  test "content may change, what an entry is may not" do
    call = Entry.call_requested("deploy", %{to: "staging"}, source: {{"main", 4}, 1})

    assert Rules.same_identity?(call, put_in(call.data.args, %{to: "prod"}))
    assert Rules.same_identity?(call, put_in(call.data.meta, %{wake: false}))

    assert Rules.same_identity?(call, background(call, true))

    refute Rules.same_identity?(call, put_in(call.data.tool, "lint"))
    refute Rules.same_identity?(call, put_in(call.data.source, {{"main", 4}, 2}))
    refute Rules.same_identity?(call, %{call | version: 3})
    refute Rules.same_identity?(call, Entry.run_finished({"main", 1}, :completed))

    assigned = Entry.assigns_changed(mode: :plan)
    assert Rules.same_identity?(assigned, put_in(assigned.data.assigns, %{}))
    refute Rules.same_identity?(assigned, put_in(assigned.data.by, :app))
  end
end
