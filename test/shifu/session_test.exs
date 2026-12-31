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
    entry = Entry.put_position(entry, {session.line, session.number + 1}, @at)

    session
    |> Session.record(entry)
    |> Session.prune(entry)
  end

  defp input(id \\ nil), do: Entry.input_received(id, "hi")
  defp call(name), do: Entry.call_requested(name, %{})

  defp finished(number, outcome \\ :ok),
    do: Entry.call_finished({"main", number}, outcome, nil)

  test "a new Session is empty" do
    assert Session.new("s_1") == %Session{
             id: "s_1",
             line: "main",
             number: 0,
             path: [],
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
      assert session.run == %Run{started_at: {"main", 1}, stopped_at: nil}

      session = add(session, input())
      assert session.run.started_at == {"main", 1}

      session = add(session, Entry.run_finished(:done))
      assert session.run == nil
      assert session.number == 3
    end

    test "opens with a call when there is no input" do
      assert fold([call("model")]).run.started_at == {"main", 1}
    end

    test "is not opened by a stop or a custom entry" do
      assert fold([Entry.stop_requested(:run, "x1"), Entry.custom_recorded("paused", nil)]).run ==
               nil
    end
  end

  test "values that are assigned replace earlier ones, and open no Run" do
    session = fold([Entry.assigns_changed(a: 1, b: 1), Entry.assigns_changed(%{b: 2, c: nil})])
    assert %Session{run: nil, assigns: %{a: 1, b: 2, c: nil}} = session
  end

  describe "calls" do
    test "are identified by the position of their request" do
      session =
        fold([input(), Entry.call_requested("lint", %{path: "lib"}, source: {{"main", 3}, 1})])

      assert session.calls == %{
               {"main", 2} => %Call{
                 tool: "lint",
                 args: %{path: "lib"},
                 source: {{"main", 3}, 1},
                 mode: :foreground,
                 meta: %{},
                 stopping: false,
                 outcome: nil
               }
             }
    end

    test "that are finished stay until the Run is" do
      session = fold([input(), call("lint"), finished(2)])
      assert session.calls[{"main", 2}].outcome == :ok

      assert add(session, Entry.run_finished(:done)).calls == %{}
    end

    test "in the background outlive the Run, and are dropped once finished" do
      session =
        fold([
          input(),
          Entry.call_requested("tests", %{}, wake: false),
          Entry.call_deferred({"main", 2}, %{note: "running"}),
          Entry.run_finished(:done)
        ])

      assert session.run == nil

      assert %Call{mode: :background, meta: %{wake: false, note: "running"}} =
               session.calls[{"main", 2}]

      entry = Entry.put_position(finished(2), {"main", 5}, @at)
      recorded = Session.record(session, entry)
      assert recorded.calls[{"main", 2}].outcome == :ok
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
          Entry.call_deferred({"main", 3}),
          Entry.stop_requested(:run, "x1")
        ])

      assert Plugin.stopping?(session)

      assert Map.new(session.calls, fn {id, c} -> {id, c.stopping} end) ==
               %{{"main", 2} => false, {"main", 3} => false, {"main", 4} => true}
    end

    test "of one call leaves the Run alone" do
      session = fold([input(), call("tests"), Entry.stop_requested({"main", 2}, "x1")])

      refute Plugin.stopping?(session)
      assert session.calls[{"main", 2}].stopping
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

      assert session.run == %Run{started_at: {"main", 4}, stopped_at: {"main", 3}}

      session = add(session, Entry.run_finished(:stopped))
      assert session.run == %Run{started_at: {"main", 4}, stopped_at: nil}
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
      assert session.run == %Run{started_at: {"main", 5}}
    end

    test "without a Run changes nothing" do
      session = fold([Entry.stop_requested(:run, "x1")])
      assert session.run == nil
      refute Plugin.stopping?(session)
      assert add(session, input()).run == %Run{started_at: {"main", 2}}
    end
  end

  describe "IDs" do
    test "of inputs, stops and custom entries are looked up separately" do
      custom = Entry.custom_recorded("paused", nil, entry_id: "a")
      session = fold([input("a"), Entry.stop_requested(:run, "a"), custom])

      assert Session.find_duplicate(session, input("a")) == {"main", 1}
      assert Session.find_duplicate(session, Entry.stop_requested(:run, "a")) == {"main", 2}
      assert Session.find_duplicate(session, custom) == {"main", 3}
      assert Session.find_duplicate(session, input("b")) == nil
    end

    test "of a call are found in its source" do
      call = Entry.call_requested("lint", %{}, source: {:app, "a"})
      session = fold([call, Entry.call_requested("lint", %{}, source: {{"main", 3}, 1})])

      assert session.ids == %{{:call_requested, "a"} => {"main", 1}}
      assert Session.find_duplicate(session, call) == {"main", 1}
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
      changed = %{view | assigns: %{lint: :ok}, private: %{dirty: false}, number: 9, id: "x"}

      assert Session.merge(session, Lint, changed) == %Session{
               id: "s_1",
               assigns: %{lint: :ok},
               private: %{Approval => %{open: 1}, Lint => %{dirty: false}}
             }

      assert Enum.sort(Session.ignored(view, changed)) == [:id, :number]
      assert Session.ignored(view, %{changed | number: 0, id: "s_1"}) == []
    end
  end

  test "an entry out of order is refused" do
    session = Session.new("s_1")
    unwritten = %{input() | line: "main"}

    assert_raise ArgumentError, ~r/entry 1 of the line "main", got: nil/, fn ->
      Session.record(session, unwritten)
    end

    for update <- [&Session.record/2, &Session.skip/2] do
      assert_raise ArgumentError, ~r/entry 1 of the line "main", got: 2/, fn ->
        update.(session, Entry.put_position(input(), {"main", 2}, @at))
      end
    end
  end

  describe "a path through several lines" do
    # The main line up to its fork, and the fork, which goes on from 2. The entries of the
    # path are marked with `:on`.
    defp on_line(line, steps) do
      Enum.reduce(steps, %{Session.new("s_1") | line: line}, fn {how, position, entry}, session ->
        entry = Entry.put_position(entry, position, @at)
        if how == :on, do: Session.record(session, entry), else: Session.skip(session, entry)
      end)
    end

    defp of_the_fork do
      on_line("4", [
        {:on, {"main", 1}, input("m1")},
        {:on, {"main", 2}, call("lint")},
        {:off, {"main", 3}, input("m3")},
        {:off, {"main", 4}, call("fork")},
        {:on, {"4", 1}, Entry.fork_started({"main", 2})},
        {:on, {"4", 2}, input("f1")}
      ])
    end

    test "has the stretches of each, newest first, and the number of the line itself" do
      session = of_the_fork()
      assert %{line: "4", number: 2, path: [{"4", 1, 2}, {"main", 1, 2}]} = session
      assert Map.keys(session.calls) == [{"main", 2}]
      assert session.run.started_at == {"main", 1}
    end

    test "has only the IDs that were sent to the line itself" do
      session = of_the_fork()
      assert session.ids == %{{:input_received, "f1"} => {"4", 2}}
      assert Session.find_duplicate(session, input("m1")) == nil
    end

    # The main line goes on from 1, so 2 and 3 are off its path.
    defp rewound do
      on_line("main", [
        {:on, {"main", 1}, input("m1")},
        {:off, {"main", 2}, input("m2")},
        {:off, {"main", 3}, call("lint")},
        {:on, {"main", 4}, Entry.thread_rewound({"main", 1}, "r1")},
        {:on, {"main", 5}, input("m5")}
      ])
    end

    test "leaves out what a rewind has left, though its number and its ID count" do
      session = rewound()
      assert %{number: 5, path: [{"main", 4, 5}, {"main", 1, 1}], calls: calls} = session
      assert calls == %{}
      assert Session.find_duplicate(session, input("m2")) == {"main", 2}
      # The ID of the rewind counts as received, too.
      again = Entry.thread_rewound({"main", 1}, "r1")
      assert Session.find_duplicate(session, again) == {"main", 4}
    end

    test "tells which position is later" do
      fork = of_the_fork()
      in_order = [{"main", 1}, {"main", 2}, {"4", 1}, {"4", 2}]
      assert_in_order(fork, in_order)
      # The higher number is on the line that comes first.
      assert Session.later?(fork, {"4", 1}, {"main", 2})

      assert_in_order(rewound(), [{"main", 1}, {"main", 4}, {"main", 5}])
    end

    test "has everything after what isn't on it, or before the start" do
      for {session, off} <- [
            {of_the_fork(), [{"main", 0}, {"main", 3}, {"4", 3}, {"9", 1}]},
            {rewound(), [{"main", 0}, {"main", 2}, {"main", 3}, {"main", 6}]}
          ],
          position <- off do
        assert Session.later?(session, {"main", 1}, position)
        refute Session.later?(session, position, {"main", 1})
        for other <- off, do: refute(Session.later?(session, position, other))
      end

      refute Session.later?(Session.new("s_1"), {"main", 1}, {"main", 0})
    end

    # Each is later than those before it, and none than itself or those after it.
    defp assert_in_order(session, positions) do
      indexed = Enum.with_index(positions)

      for {one, at} <- indexed, {other, other_at} <- indexed do
        assert Session.later?(session, one, other) == at > other_at
      end
    end

    test "a stop on one line that comes after a Run on another one still stops it" do
      session =
        on_line("4", [
          {:on, {"main", 1}, Entry.custom_recorded("n", 1)},
          {:on, {"main", 2}, input("m1")},
          {:on, {"4", 1}, Entry.fork_started({"main", 2})},
          {:on, {"4", 2}, Entry.stop_requested(:run, "x1")},
          {:on, {"4", 3}, Entry.run_finished(:stopped)}
        ])

      assert session.run == nil
    end
  end

  test "a stop for everything covers the calls in the background, and no finished one" do
    session =
      fold([
        input(),
        call("lint"),
        call("tests"),
        finished(2),
        Entry.call_deferred({"main", 3}),
        Entry.stop_all()
      ])

    assert session.run.stopped_at == {"main", 6}

    assert Map.new(session.calls, fn {id, call} -> {id, call.stopping} end) ==
             %{{"main", 2} => false, {"main", 3} => true}

    # The Run may be over by then.
    idle =
      fold([
        call("tests"),
        Entry.call_deferred({"main", 1}),
        Entry.run_finished(:done),
        Entry.stop_all()
      ])

    assert %{run: nil, calls: %{{"main", 1} => %{stopping: true}}} = idle
  end
end
