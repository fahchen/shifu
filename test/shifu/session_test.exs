defmodule Shifu.SessionTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Plugin
  alias Shifu.Session
  alias Shifu.Session.Call
  alias Shifu.Session.Run

  @at ~U[2026-12-23 12:30:00Z]

  defp fold(entries), do: Enum.reduce(entries, Session.new("s_1"), &add(&2, &1))

  defp add(session, entry) do
    entry = Entry.put_position(entry, session.position + 1, @at)

    session
    |> Session.record(entry)
    |> Session.prune(entry)
  end

  defp input(id \\ nil), do: Entry.input_received(id, "hi")
  defp call(name), do: Entry.call_requested(name, %{})
  defp finished(id, outcome \\ :ok), do: Entry.call_finished(id, outcome, nil)

  test "replays entries written before every type had metadata" do
    before_meta = fn entry -> %{entry | data: Map.delete(entry.data, :meta)} end

    session =
      fold([
        before_meta.(input("m1")),
        call("model"),
        before_meta.(finished(2)),
        before_meta.(Entry.run_finished(:done)),
        before_meta.(Entry.stop_requested(:run, "x1")),
        before_meta.(Entry.custom("note", "old entry"))
      ])

    assert %{position: 6, run: nil, calls: %{}} = session
  end

  test "a new Session is empty" do
    assert Session.new("s_1") == %Session{
             id: "s_1",
             position: 0,
             run: nil,
             calls: %{},
             ids: %{},
             assigns: %{},
             private: %{}
           }
  end

  describe "a Run" do
    test "opens with the first input and closes with run_finished" do
      session = fold([input()])
      assert session.run == %Run{started_at: 1, stopped_at: nil}

      session = add(session, input())
      assert session.run.started_at == 1

      session = add(session, Entry.run_finished(:done))
      assert session.run == nil
      assert session.position == 3
    end

    test "opens with a call when there is no input" do
      assert fold([call("model")]).run.started_at == 1
    end

    test "is not opened by a stop or a custom entry" do
      assert fold([Entry.stop_requested(:run, "x1"), Entry.custom("paused", nil)]).run == nil
    end
  end

  test "values that are assigned replace earlier ones, and open no Run" do
    session = fold([Entry.assigned(a: 1, b: 1), Entry.assigned(%{b: 2, c: nil})])
    assert %Session{run: nil, assigns: %{a: 1, b: 2, c: nil}} = session
  end

  describe "calls" do
    test "are identified by the position of their request" do
      session = fold([input(), Entry.call_requested("lint", %{path: "lib"}, source: {3, 1})])

      assert session.calls == %{
               2 => %Call{
                 tool: "lint",
                 args: %{path: "lib"},
                 source: {3, 1},
                 mode: :foreground,
                 meta: %{},
                 stopping: false,
                 outcome: nil
               }
             }
    end

    test "that are finished stay until the Run is" do
      session = fold([input(), call("lint"), finished(2)])
      assert session.calls[2].outcome == :ok

      assert add(session, Entry.run_finished(:done)).calls == %{}
    end

    test "in the background outlive the Run, and are dropped once finished" do
      session =
        fold([
          input(),
          Entry.call_requested("tests", %{}, wake: false),
          Entry.call_deferred(2, %{note: "running"}),
          Entry.run_finished(:done)
        ])

      assert session.run == nil

      assert %Call{mode: :background, meta: %{wake: false, note: "running"}} =
               session.calls[2]

      entry = Entry.put_position(finished(2), 5, @at)
      recorded = Session.record(session, entry)
      assert recorded.calls[2].outcome == :ok
      assert Session.prune(recorded, entry).calls == %{}
    end

    test "can't be finished without having been requested" do
      assert_raise KeyError, fn -> fold([input(), finished(7)]) end
    end
  end

  describe "a stop" do
    test "of the Run covers its unfinished foreground calls only" do
      session =
        fold([
          input(),
          call("lint"),
          call("tests"),
          call("ticket"),
          finished(2),
          Entry.call_deferred(3),
          Entry.stop_requested(:run, "x1")
        ])

      assert Plugin.stopping?(session)

      assert Map.new(session.calls, fn {id, c} -> {id, c.stopping} end) ==
               %{2 => false, 3 => false, 4 => true}
    end

    test "of one call leaves the Run alone" do
      session = fold([input(), call("tests"), Entry.stop_requested(2, "x1")])

      refute Plugin.stopping?(session)
      assert session.calls[2].stopping
    end

    test "leaves later input to the next Run" do
      session =
        fold([
          input(),
          call("tests"),
          Entry.stop_requested(:run, "x1"),
          input(),
          input(),
          finished(2, :cancelled)
        ])

      assert session.run == %Run{started_at: 4, stopped_at: 3}

      session = add(session, Entry.run_finished(:stopped))
      assert session.run == %Run{started_at: 4, stopped_at: nil}
      assert session.calls == %{}
    end

    test "also covers input that waits for the next Run" do
      session =
        fold([
          input(),
          Entry.stop_requested(:run, "x1"),
          input(),
          Entry.stop_requested(:run, "x2")
        ])

      assert add(session, Entry.run_finished(:stopped)).run == nil

      # Until the next input.
      session = session |> add(input()) |> add(Entry.run_finished(:stopped))
      assert session.run == %Run{started_at: 5}
    end

    test "without a Run changes nothing" do
      session = fold([Entry.stop_requested(:run, "x1")])
      assert session.run == nil
      refute Plugin.stopping?(session)
      assert add(session, input()).run == %Run{started_at: 2}
    end
  end

  describe "IDs" do
    test "of inputs, stops and custom entries are looked up separately" do
      custom = Entry.custom("paused", nil, entry_id: "a")
      session = fold([input("a"), Entry.stop_requested(:run, "a"), custom])

      assert Session.find_duplicate(session, input("a")) == 1
      assert Session.find_duplicate(session, Entry.stop_requested(:run, "a")) == 2
      assert Session.find_duplicate(session, custom) == 3
      assert Session.find_duplicate(session, input("b")) == nil
    end

    test "of a call are found in its source" do
      call = Entry.call_requested("lint", %{}, source: {:app, "a"})
      session = fold([call, Entry.call_requested("lint", %{}, source: {3, 1})])

      assert session.ids == %{{:call_requested, "a"} => 1}
      assert Session.find_duplicate(session, call) == 1
      assert Session.find_duplicate(session, input("a")) == nil
    end

    test "don't matter for entries without one" do
      session = fold([input()])

      assert session.ids == %{}
      assert Session.find_duplicate(session, input()) == nil
    end
  end

  describe "a plugin" do
    test "sees its own private state and nobody else's" do
      session = %{Session.new("s_1") | private: %{Lint => %{dirty: true}, Approval => %{}}}

      assert Session.view(session, Lint).private == %{dirty: true}
      assert Session.view(session, Unknown).private == %{}
      assert Session.view(session, {Lint, :docs}).private == %{}
    end

    test "sees who it is" do
      session = Session.new("s_1")
      assert session.plugin == nil

      for id <- [Lint, {Lint, :docs}] do
        view = Session.view(session, id)
        assert view.plugin == id
        assert Session.merge(session, id, view).plugin == nil
        assert Session.ignored(view, %{view | plugin: Approval}) == [:plugin]
      end
    end

    test "changes assigns and its own private state, nothing else" do
      session = %{Session.new("s_1") | private: %{Approval => %{open: 1}}}
      view = Session.view(session, Lint)
      changed = %{view | assigns: %{lint: :ok}, private: %{dirty: false}, position: 9, id: "x"}

      assert Session.merge(session, Lint, changed) == %Session{
               id: "s_1",
               assigns: %{lint: :ok},
               private: %{Approval => %{open: 1}, Lint => %{dirty: false}}
             }

      assert Enum.sort(Session.ignored(view, changed)) == [:id, :position]
      assert Session.ignored(view, %{changed | position: 0, id: "s_1"}) == []
    end
  end

  test "an entry out of order is refused" do
    session = Session.new("s_1")

    assert_raise ArgumentError, ~r/position 1, got: nil/, fn ->
      Session.record(session, input())
    end

    assert_raise ArgumentError, ~r/position 1, got: 2/, fn ->
      Session.record(session, Entry.put_position(input(), 2, @at))
    end
  end
end
