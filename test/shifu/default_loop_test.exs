defmodule Shifu.DefaultLoopTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Fold
  alias Shifu.Session

  setup do
    %{session: Fold.new([DefaultLoop])}
  end

  describe "asking the model" do
    test "happens for an input, and its answer finishes the Run", %{session: s} do
      assert next(s) == :pass

      s = fold(s, [Entry.input_received("m1", "hi")])
      assert next(s) == :run

      s = start(s)
      assert {:ok, [request]} = next(s)
      assert %{tool: "model", args: args, source: DefaultLoop, meta: meta} = request.data
      assert {args, meta} == {%{}, %{}}

      s = fold(s, [request])
      assert next(s) == {:wait, :calls}

      s = fold(s, [answer({"main", 3}, "hello")])
      # Which is the end of the Run.
      assert next(s) == :pass

      s = over(s)
      assert next(s) == :pass

      assert s.assigns.messages == [
               %{role: :user, position: {"main", 1}, content: "hi"},
               %{
                 role: :assistant,
                 position: {"main", 4},
                 request: {"main", 3},
                 content: %{text: "hello", tools: []}
               }
             ]
    end

    test "gets by with half an answer, or an empty one", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask()
      tool = %{name: "read", args: %{}}

      for {given, answer} <- [
            {%{text: "hello"}, %{text: "hello", tools: []}},
            {%{tools: [tool], id: 1}, %{text: nil, tools: [tool], id: 1}},
            {%{}, %{text: nil, tools: []}}
          ] do
        written = write(s, Entry.call_finished({"main", 3}, :ok, given))
        assert List.last(written.assigns.messages).content == answer

        case next(written) do
          {:ok, [%{data: %{tool: "read"}}]} -> assert answer.tools == [tool]
          :pass -> assert answer.tools == []
        end
      end
    end

    test "leaves what other calls return as it is", %{session: s} do
      s = fold(s, [Entry.call_requested("model", %{}, source: Other)])
      entry = Entry.call_finished({"main", 1}, :ok, %{id: 1})
      assert prepare(s, entry) == entry
    end

    test "uses the arguments from the options" do
      plugins = [{DefaultLoop, model_params: %{model: "large"}}]

      s =
        plugins
        |> Fold.new()
        |> Fold.apply_entries(plugins, [
          Entry.run_started(:model, true),
          Entry.input_received("m1", "hi")
        ])

      assert {:ok, [%{data: %{args: %{model: "large"}}}]} = next(s)
    end

    test "refuses options it doesn't know" do
      assert_raise ArgumentError, fn -> Fold.new([{DefaultLoop, modell: "large"}]) end
    end

    test "goes on when an input arrived after the request", %{session: s} do
      s =
        s
        |> fold([Entry.input_received("m1", "hi")])
        |> ask()
        |> fold([Entry.input_received("m2", "and another thing"), answer({"main", 3}, "hello")])
        |> ask()

      assert next(s) == {:wait, :calls}

      s = fold(s, [answer({"main", 8}, "sure")])
      assert next_run(s) == :pass
    end

    test "waits for the foreground calls of other plugins", %{session: s} do
      s =
        fold(s, [
          Entry.run_started(:model, true),
          Entry.input_received("m1", "hi"),
          Entry.call_requested("lint", %{}, source: SomePlugin)
        ])

      assert next(s) == {:wait, :calls}
    end

    test "leaves custom entries of others alone, whatever it is waiting for", %{session: s} do
      input = fold(s, [Entry.input_received("m1", "fix it")])
      requested = ask(input)
      todo = fold(requested, [answer({"main", 3}, "", [{"edit", %{}}])])
      {:ok, calls} = next(todo)
      calling = fold(todo, calls)
      stopped = fold(calling, [Entry.stop_requested(:run, "s1")])

      for session <- [s, input, fail(input), requested, todo, calling, stopped],
          entry <- customs_of_others() do
        assert check(session, entry) == :ok

        after_it = fold(session, [entry])
        assert after_it.assigns == session.assigns
        assert after_it.private == session.private
        assert next(after_it) == next(session)
      end
    end
  end

  describe "a Run" do
    test "asks the model once, and what comes after that is for the next one", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask()
      s = fold(s, [answer({"main", 3}, "hello"), Entry.input_received("m2", "and?")])
      assert next(s) == :pass
      assert next_run(s) == :run
    end

    test "that is there for calls doesn't ask, and leaves the inputs to the next", %{session: s} do
      s = s |> start(:call) |> fold([Entry.input_received("m1", "hi")])
      assert next_run(s) == :run

      s = fold(s, [Entry.stop_requested(:run, "s1")])
      assert s |> over(:cancelled, :stopped) |> next() == :run
    end

    test "with nothing to tell the model doesn't ask it", %{session: s} do
      assert s |> start() |> next_run() == :pass
    end

    test "that is stopped takes along what it was about, and not what came since", context do
      input = &Entry.input_received(&1, "hi")
      stop = Entry.stop_requested(:run, "s1")
      asked = context.session |> fold([input.("m1")]) |> ask()
      # The request wasn't written yet, or there never was one.
      before = context.session |> start() |> fold([input.("m1")])

      for {session, entries, status, next} <- [
            {asked, [stop], :cancelled, :pass},
            {asked, [input.("m2"), stop], :cancelled, :run},
            {asked, [stop, input.("m2")], :cancelled, :run},
            {before, [stop], :cancelled, :pass},
            {before, [stop, input.("m2")], :cancelled, :run},
            {before, [], :failed, :pass}
          ] do
        assert session |> fold(entries) |> over(status) |> next() == next
      end
    end

    test "is not opened for results that came before a stop, but for inputs", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask()
      s = fold(s, [answer({"main", 3}, nil, [{"read", %{}}])])
      {:ok, calls} = next(s)
      s = s |> fold(calls) |> fold([Entry.call_finished({"main", 5}, :ok, "text")]) |> over()
      assert next(s) == :run

      stopped = fold(s, [Entry.stop_requested(:run, "s1")])
      assert next(stopped) == :pass
      assert stopped |> fold([Entry.input_received("m2", "go on")]) |> next() == :run
    end
  end

  describe "the conclusion of a line" do
    test "is its last answer, and nothing in a fork that has none", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask()
      s = fold(s, [answer({"main", 3}, "hello")])
      assert s.assigns.conclusion == "hello"

      fork = fold(%{s | line: "9", number: 0}, [Entry.fork_started({"main", 4})])
      assert fork.assigns.conclusion == nil
    end
  end

  describe "a request that fails" do
    test "is not sent again by the loop, and the next input has the model asked again",
         %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> fail()
      assert next(s) == {:fail, {:model_failed, :overloaded}}

      s = over(s, :failed, {:model_failed, :overloaded})
      assert next(s) == :pass

      s = fold(s, [Entry.input_received("m2", "are you there?")])
      assert next(s) == :run
      assert Enum.map(s.assigns.messages, & &1.role) == [:user, :user]
    end

    test "is one with any other outcome than an answer", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask()

      for {outcome, value} <- [
            denied: :no_budget,
            result_denied: %{was: :ok, reason: :secret},
            unknown: :lost
          ] do
        failed = fold(s, [Entry.call_finished({"main", 3}, outcome, value)])
        assert next(failed) == {:fail, {:model_failed, value}}
        ended = over(failed, :failed, {:model_failed, value})
        assert ended |> fold([DefaultLoop.retry_model()]) |> next() == :run
      end
    end

    test "is also one with an answer that the loop can't read", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask()

      for wrong <- [
            "hello",
            nil,
            %{"text" => "hello", "tools" => []},
            %{text: "hello", tools: nil},
            %{text: "hello", tools: ["read"]},
            %{text: "hello", tools: [%{name: "read"}]},
            %{text: "hello", tools: [%{name: :read, args: %{}}]},
            %{text: 5, tools: []}
          ] do
        failed = write(s, Entry.call_finished({"main", 3}, :ok, wrong))
        assert {:fail, {:model_failed, _wrong}} = next(failed)
        assert Enum.map(failed.assigns.messages, & &1.role) == [:user]
      end

      # Nor does a failure become an answer by what is in it.
      failed = write(s, Entry.call_finished({"main", 3}, :error, %{text: "too long", tools: []}))
      assert {:fail, {:model_failed, %{text: "too long"}}} = next(failed)
    end

    test "is over with the Run", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> fail()

      s = s |> fold([Entry.stop_requested(:run, "s1")]) |> over(:cancelled, :stopped)
      assert next(s) == :pass
      assert s |> fold([DefaultLoop.retry_model()]) |> next() == :pass

      s = s |> fold([Entry.input_received("m2", "try again")]) |> start()
      assert {:ok, [_request]} = next(s)
    end

    test "is sent again when the application says so", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> fail()
      # Also if it says so before the Run has ended.
      early =
        s |> fold([DefaultLoop.retry_model()]) |> over(:failed, {:model_failed, :overloaded})

      assert next(early) == :run

      s = s |> over(:failed, {:model_failed, :overloaded}) |> fold([DefaultLoop.retry_model()])
      assert next(s) == :run
      # That may fail as well.
      assert s |> fail() |> next() == {:fail, {:model_failed, :overloaded}}
    end
  end

  describe "tools" do
    setup %{session: s} do
      %{session: s |> fold([Entry.input_received("m1", "fix it")]) |> ask()}
    end

    test "are created as the model asked for them, and their results go back", %{session: s} do
      s =
        fold(s, [
          answer({"main", 3}, nil, [{"read", %{"path" => "a"}}, {"read", %{"path" => "b"}}])
        ])

      assert {:ok, [first, second]} = next(s)
      assert first == Entry.call_requested("read", %{"path" => "a"}, source: {{"main", 4}, 1})
      assert second == Entry.call_requested("read", %{"path" => "b"}, source: {{"main", 4}, 2})

      s = fold(s, [first, second, Entry.call_finished({"main", 6}, :ok, "B")])
      assert next(s) == {:wait, :calls}

      s = fold(s, [Entry.call_finished({"main", 5}, :error, :enoent)])
      assert next_run(s) == :run

      assert Enum.drop(s.assigns.messages, 2) == [
               %{
                 role: :tool,
                 position: {"main", 7},
                 source: {{"main", 4}, 2},
                 name: "read",
                 content: {:ok, "B"},
                 note: nil
               },
               %{
                 role: :tool,
                 position: {"main", 8},
                 source: {{"main", 4}, 1},
                 name: "read",
                 content: {:error, :enoent},
                 note: nil
               }
             ]
    end

    test "that are held back are proposed again", %{session: s} do
      s = fold(s, [answer({"main", 3}, nil, [{"edit", %{}}, {"deploy", %{}}])])
      assert {:ok, [edit, deploy]} = next(s)

      s = fold(s, [edit])
      assert next(s) == {:ok, [deploy]}

      s =
        fold(s, [
          Entry.call_finished({"main", 5}, :ok, "done"),
          Entry.input_received("m2", "hurry")
        ])

      assert next(s) == {:ok, [deploy]}
    end

    test "that are denied give the model the reason", %{session: s} do
      s = fold(s, [answer({"main", 3}, nil, [{"deploy", %{}}])])
      assert {:ok, [deploy]} = next(s)

      s = fold(s, [deploy, Entry.call_finished({"main", 5}, :denied, :not_today)])

      assert next_run(s) == :run
      assert List.last(s.assigns.messages).content == {:denied, :not_today}
    end

    test "are denied unless they are for the model", %{session: s} do
      s = %{
        s
        | tools: %{
            "read" => %{description: "Reads a file.", input_schema: %{}, output_schema: %{}}
          }
      }

      s = fold(s, [answer({"main", 3}, nil, [{"read", %{}}, {"slack_post", %{}}])])
      assert {:ok, [read, post]} = next(s)

      assert check(s, read) == :ok
      assert check(s, post) == {:deny, :unknown_tool}
      assert check(s, Entry.call_requested("slack_post", %{}, source: SomePlugin)) == :ok
      assert check(s, Entry.call_requested("slack_post", %{}, source: {SomePlugin, 1})) == :ok
    end

    test "may be called like the model", %{session: s} do
      s = fold(s, [answer({"main", 3}, nil, [{"model", %{}}])])
      assert {:ok, [tool]} = next(s)

      s = fold(s, [tool, Entry.call_finished({"main", 5}, :ok, "not an answer")])

      assert next_run(s) == :run

      assert %{role: :tool, source: {{"main", 4}, 1}, name: "model"} =
               List.last(s.assigns.messages)
    end

    test "of other plugins are news as well", %{session: s} do
      lint = Entry.call_requested("lint", %{}, source: SomePlugin)

      s =
        fold(s, [
          answer({"main", 3}, "done"),
          lint,
          Entry.call_finished({"main", 5}, :ok, ["unused variable"])
        ])

      assert next_run(s) == :run
      assert %{source: SomePlugin, name: "lint"} = List.last(s.assigns.messages)
    end
  end

  describe "a tool that fails" do
    setup %{session: s} do
      %{session: s |> fold([Entry.input_received("m1", "fix it")]) |> ask()}
    end

    # The model asks for it, and this is what becomes of it.
    defp ask_for(session, tool, args, outcome, value) do
      session = %{session | tools: %{tool => %{}}}
      session = fold(session, [answer(tip(session), nil, [{tool, args}])])
      {:ok, [call]} = next(session)
      verdict = check(session, call)
      call_id = {"main", session.number + 1}
      session = fold(session, [call, Entry.call_finished(call_id, outcome, value)])
      {verdict, List.last(session.assigns.messages), ask(session)}
    end

    test "tells the model where something may have been done", %{session: s} do
      for {outcome, value, words} <- [
            {:error, {:exit, "** (RuntimeError) oops"}, "broke"},
            {:error, :timeout, "too long"},
            {:error, {:invalid_output, ["#: no"], 42}, "isn't as expected"},
            {:result_denied, %{was: :error, reason: :secret}, "can't be shown"},
            {:unknown, :lost, "Nobody knows"}
          ] do
        assert {:ok, message, _session} = ask_for(s, "deploy", %{}, outcome, value)
        assert message.content == {outcome, value}
        assert message.note =~ words
        assert message.note =~ "Look before you do it again."
      end

      refused = %{was: :ok, reason: :secret}
      assert {:ok, %{note: note}, _session} = ask_for(s, "deploy", %{}, :result_denied, refused)
      assert note == "It was done, but its result can't be shown."
      assert {:ok, %{note: nil}, _session} = ask_for(s, "deploy", %{}, :error, "no disk")
    end

    test "again and again is denied", %{session: s} do
      {:ok, _message, s} = ask_for(s, "tests", %{}, :error, "red")
      refused = %{was: :ok, reason: :secret}
      {:ok, _message, s} = ask_for(s, "tests", %{}, :result_denied, refused)
      {:ok, _message, s} = ask_for(s, "tests", %{"only" => "a"}, :error, "red")
      {:ok, _message, s} = ask_for(s, "tests", %{}, :error, :timeout)

      assert {{:deny, {:keeps_failing, 3} = reason}, message, s} =
               ask_for(s, "tests", %{}, :denied, {:keeps_failing, 3})

      assert message.content == {:denied, reason}
      assert message.note =~ "The last 3 calls"
      assert message.note =~ "had their result refused"

      # Other arguments, the user, or something that worked: it may be different now.
      assert {:ok, _message, _s} = ask_for(s, "tests", %{"only" => "a"}, :ok, "green")
      asked = s |> fold([answer(tip(s), "no"), Entry.input_received("m2", "again")]) |> ask()
      assert {:ok, _message, _s} = ask_for(asked, "tests", %{}, :ok, "green")
      {:ok, _message, s} = ask_for(s, "edit", %{}, :ok, "done")
      assert {:ok, _message, _s} = ask_for(s, "tests", %{}, :ok, "green")
    end

    test "is not helped by what plugins call", %{session: s} do
      red = &ask_for(&1, "tests", %{}, :error, "red")
      {:ok, _message, s} = red.(s)
      {:ok, _message, s} = red.(s)
      {:ok, _message, s} = red.(s)

      format = Entry.call_requested("format", %{}, source: {SomePlugin, 1})
      done = Entry.call_finished({"main", s.number + 1}, :ok, "done")
      s = s |> fold([format, done, answer(tip(s), "let me see")]) |> ask()

      assert {{:deny, {:keeps_failing, 3}}, _message, _s} = red.(s)
    end

    test "may do so as often as configured" do
      s = Fold.new([{DefaultLoop, max_repeats: 1}])
      s = s |> fold([Entry.input_received("m1", "fix it")]) |> ask()
      {:ok, _message, s} = ask_for(s, "tests", %{}, :error, "red")
      assert {{:deny, _reason}, _message, _s} = ask_for(s, "tests", %{}, :denied, :no)
    end
  end

  describe "an entry for the loop" do
    test "is rejected if the application got it wrong", %{session: s} do
      right = [
        DefaultLoop.retract_input("m1"),
        DefaultLoop.retract_input(nil),
        DefaultLoop.compacted({"main", 4}, "They said hi."),
        DefaultLoop.retry_model()
      ]

      by = fn entry, who -> put_in(entry.data.by, who) end

      log =
        capture_log(fn ->
          for entry <- right, who <- [:app, Other], do: assert(check(s, by.(entry, who)) == :ok)
        end)

      refute log =~ "Other wrote"

      upto = {"main", 4}

      wrong = [
        {"retract_input", [nil, "m1", [], [input_id: "m1"], %{}, %{id: "m1"}]},
        {"retract_input", [%{input_id: "m1", why: "typo"}, %{"input_id" => "m1"}]},
        {"compacted",
         [nil, "all", %{upto: upto}, %{summary: "all"}, %{upto: upto, summary: nil}]},
        {"compacted", [%{upto: 3, summary: "all"}, %{upto: {"main", -1}, summary: "all"}]},
        {"compacted", [%{upto: "3", summary: "all"}, %{upto: upto, summary: "all", keep: 1}]}
      ]

      for {name, datas} <- wrong, data <- datas do
        entry = Entry.custom_recorded(name, data)
        assert check(s, by.(entry, :app)) == {:deny, {:invalid_data, name}}
        # A plugin that gets it wrong must not hold up what it was added to.
        log = capture_log(fn -> assert check(s, by.(entry, Other)) == :ok end)
        assert log =~ "Other wrote a custom entry \"#{name}\""
      end
    end
  end

  describe "background calls" do
    setup %{session: s} do
      s =
        s
        |> fold([Entry.input_received("m1", "run the tests")])
        |> ask()
        |> fold([answer({"main", 3}, nil, [{"tests", %{}}])])

      {:ok, tools} = next(s)
      %{session: fold(s, tools)}
    end

    test "show the model a note first, and their result opens a new Run", %{session: s} do
      s = s |> fold([Entry.call_deferred({"main", 5}, %{note: "job 7"})]) |> ask()

      assert %{source: {{"main", 4}, 1}, content: {:running, "job 7"}} =
               List.last(s.assigns.messages)

      s = fold(s, [answer({"main", 9}, "they are running")])
      assert next(s) == :pass
      s = over(s)
      assert next(s) == :pass

      s = fold(s, [Entry.call_finished({"main", 5}, :ok, "2 failures")])
      assert s.run == nil
      assert next(s) == :run

      assert %{source: {{"main", 4}, 1}, content: {:ok, "2 failures"}} =
               List.last(s.assigns.messages)
    end

    test "with wake: false don't wake the model", %{session: s} do
      s = s |> fold([Entry.call_deferred({"main", 5}, %{wake: false})]) |> ask()

      s =
        fold(s, [
          answer({"main", 9}, "they are running"),
          Entry.run_finished({"main", 8}, :completed),
          Entry.call_finished({"main", 5}, :ok, "2 failures")
        ])

      assert next(s) == :pass
      assert List.last(s.assigns.messages).content == {:ok, "2 failures"}
    end

    test "of others that don't want to wake the model, don't when they get there", context do
      call = &Entry.call_requested("tests", %{}, [source: &1] ++ &2)
      # Its own answer is what the model has seen last.
      s = ask(fold(context.session, [Entry.call_finished({"main", 5}, :ok, "passed")]))
      s = fold(s, [answer({"main", 9}, "done")])
      id = {"main", s.number + 1}

      for {source, opts, moved, news?} <- [
            {{:app, "a"}, [wake: false], %{}, false},
            # Whoever started that is told.
            {{:app, "a"}, [], %{}, false},
            {{:app, "a"}, [wake: true], %{}, true},
            {SomePlugin, [wake: false], %{}, false},
            {SomePlugin, [], %{wake: false}, false},
            {SomePlugin, [], %{}, true},
            # The model waits for that one.
            {{{"main", 4}, 2}, [wake: false], %{}, true},
            {{{"main", 4}, 2}, [], %{wake: false}, true}
          ] do
        after_it = fold(s, [call.(source, opts), Entry.call_deferred(id, moved)])
        assert %{content: {:running, nil}} = List.last(after_it.assigns.messages)
        assert next_run(after_it) == if(news?, do: :run, else: :pass)

        # Their results don't either.
        done = fold(over(after_it), [Entry.call_finished(id, :ok, "done")])
        if not news?, do: assert(next(done) == :pass)
      end
    end

    test "can't be model requests", %{session: s} do
      assert check(s, Entry.call_deferred({"main", 5})) == :ok
      assert check(s, Entry.input_received("m2", "hi")) == :ok

      s = s |> fold([Entry.call_finished({"main", 5}, :ok, "passed")]) |> ask()
      deferred = Entry.call_deferred(tip(s))
      assert check(s, deferred) == {:deny, :model_in_background}

      # Nor from the start. What others ask is up to them.
      request = &Entry.call_requested("model", %{}, source: &1, background: &2)
      assert check(s, request.(DefaultLoop, true)) == {:deny, :model_in_background}
      assert check(s, request.(DefaultLoop, false)) == :ok
      assert check(s, request.(SomePlugin, true)) == :ok
    end
  end

  describe "a stop" do
    setup %{session: s} do
      %{session: s |> fold([Entry.input_received("m1", "fix it")]) |> ask()}
    end

    test "of the Run cancels tools that were not created", %{session: s} do
      s =
        fold(s, [
          answer({"main", 3}, nil, [{"edit", %{}}, {"deploy", %{}}]),
          Entry.call_requested("edit", %{}, source: {{"main", 4}, 1}),
          Entry.stop_requested(:run, "s1"),
          Entry.call_finished({"main", 5}, :cancelled, nil),
          Entry.run_finished({"main", 2}, :cancelled, :stopped)
        ])

      assert next(s) == :pass

      assert Enum.drop(s.assigns.messages, 2) == [
               %{
                 role: :tool,
                 position: {"main", 7},
                 source: {{"main", 4}, 1},
                 name: "edit",
                 content: {:cancelled, nil},
                 note: "It was stopped. Part of it may have been done."
               },
               %{
                 role: :tool,
                 position: {"main", 8},
                 source: {{"main", 4}, 2},
                 name: "deploy",
                 content: {:cancelled, nil},
                 note: "It never started."
               }
             ]
    end

    test "ends the request, and an input that comes later starts again", %{session: s} do
      s =
        fold(s, [
          Entry.stop_requested(:run, "s1"),
          Entry.call_finished({"main", 3}, :cancelled, nil)
        ])

      assert s |> over(:cancelled, :stopped) |> next() == :pass

      s =
        s
        |> fold([Entry.input_received("m2", "wait")])
        |> over(:cancelled, :stopped)
        |> ask()

      assert Enum.map(s.assigns.messages, & &1.content) == ["fix it", "wait"]
    end

    test "leaves background calls alone, and their result opens the next Run", %{session: s} do
      s =
        s
        |> fold([
          answer({"main", 3}, nil, [{"tests", %{}}]),
          Entry.call_requested("tests", %{}, source: {{"main", 4}, 1}),
          Entry.call_deferred({"main", 5})
        ])
        |> ask()
        |> fold([
          Entry.stop_requested(:run, "s1"),
          Entry.call_finished({"main", 9}, :cancelled, nil)
        ])

      # One that comes while the Run is being stopped is told with the next request.
      early = fold(s, [Entry.call_finished({"main", 5}, :ok, "2 failures")])
      assert early |> over(:cancelled, :stopped) |> next() == :pass

      s =
        s
        |> over(:cancelled, :stopped)
        |> fold([Entry.call_finished({"main", 5}, :ok, "2 failures")])

      assert s.run == nil
      assert %{content: {:ok, "2 failures"}} = List.last(ask(s).assigns.messages)
    end

    test "that an answer overtakes doesn't start its tools", %{session: s} do
      s =
        fold(s, [
          Entry.stop_requested(:run, "s1"),
          answer({"main", 3}, nil, [{"edit", %{}}]),
          Entry.run_finished({"main", 2}, :cancelled, :stopped)
        ])

      assert next(s) == :pass

      assert %{source: {{"main", 5}, 1}, content: {:cancelled, nil}} =
               List.last(s.assigns.messages)
    end

    test "of the request alone finishes the Run and is not a failure", %{session: s} do
      id = tip(s)
      s = fold(s, [Entry.stop_requested(id, "s1"), Entry.call_finished(id, :cancelled, nil)])
      assert next_run(s) == :pass
      assert s |> fold([Entry.input_received("m2", "go on")]) |> next_run() == :run
    end

    test "of one tool lets the Run go on", %{session: s} do
      s =
        fold(s, [
          answer({"main", 3}, nil, [{"edit", %{}}]),
          Entry.call_requested("edit", %{}, source: {{"main", 4}, 1}),
          Entry.stop_requested({"main", 5}, "s1"),
          Entry.call_finished({"main", 5}, :cancelled, nil)
        ])

      assert next_run(s) == :run
    end

    test "of a background call doesn't wake the model", %{session: s} do
      s =
        s
        |> fold([
          answer({"main", 3}, nil, [{"server", %{}}]),
          Entry.call_requested("server", %{}, source: {{"main", 4}, 1}),
          Entry.call_deferred({"main", 5})
        ])
        |> ask()

      s =
        fold(s, [
          answer({"main", 9}, "it is up"),
          Entry.run_finished({"main", 8}, :completed),
          Entry.stop_requested({"main", 5}, "s1"),
          Entry.call_finished({"main", 5}, :cancelled, nil)
        ])

      assert next(s) == :pass

      assert %{source: {{"main", 4}, 1}, content: {:cancelled, nil}} =
               List.last(s.assigns.messages)
    end
  end

  describe "retracting an input" do
    setup %{session: s} do
      %{session: fold(s, [Entry.input_received("m1", "delete everything")])}
    end

    test "that the model has not seen makes it as if it never came", %{session: s} do
      s = fold(s, [DefaultLoop.retract_input("m1")])

      assert s.assigns.messages == []
      assert next(s) == :pass
    end

    test "leaves the others alone", %{session: s} do
      s = fold(s, [Entry.input_received("m2", "hi"), DefaultLoop.retract_input("m1")])

      assert [%{content: "hi"}] = s.assigns.messages
      assert next(s) == :run
    end

    test "that the model has seen changes nothing", %{session: s} do
      s = s |> ask() |> fold([answer({"main", 3}, "done")])
      retracted = fold(s, [DefaultLoop.retract_input("m1")])

      assert retracted.assigns == s.assigns
      assert retracted.private == s.private
    end

    test "that is not on the Tape changes nothing", %{session: s} do
      retracted = fold(s, [DefaultLoop.retract_input("m2")])

      assert retracted.assigns == s.assigns
      assert retracted.private == s.private
    end

    test "waits for the outcome of a request that contains it", %{session: s} do
      s = s |> ask() |> fold([DefaultLoop.retract_input("m1")])
      assert [%{position: {"main", 1}}] = s.assigns.messages

      answered = fold(s, [answer({"main", 3}, "done")])
      assert [%{role: :user}, %{role: :assistant}] = answered.assigns.messages

      failed = fold(s, [Entry.call_finished({"main", 3}, :error, :overloaded)])
      assert failed.assigns.messages == []
      assert failed |> over(:failed, {:model_failed, :overloaded}) |> next() == :pass
    end

    test "works for one that arrived while the model was busy", %{session: s} do
      s =
        s
        |> ask()
        |> fold([
          Entry.input_received("m2", "wait"),
          DefaultLoop.retract_input("m2"),
          answer({"main", 3}, "done")
        ])

      assert [%{position: {"main", 1}}, %{role: :assistant}] = s.assigns.messages
      assert next_run(s) == :pass
    end

    test "works for one that a stop left behind", %{session: s} do
      s =
        s
        |> start()
        |> fold([Entry.stop_requested(:run, "s1")])
        |> over(:cancelled, :stopped)
        |> fold([DefaultLoop.retract_input("m1")])

      assert s.assigns.messages == []
      assert next(s) == :pass
    end
  end

  describe "a summary" do
    # 1 "one", 3 request, 4 asks for a and b, 7 and 8 their results, 11 request,
    # 12 "nine", 13 "ten"
    setup %{session: s} do
      s = s |> fold([Entry.input_received("m1", "one")]) |> ask()
      s = fold(s, [answer({"main", 3}, "three", [{"a", %{}}, {"b", %{}}])])
      {:ok, calls} = next(s)

      results = [
        Entry.call_finished({"main", 5}, :ok, 1),
        Entry.call_finished({"main", 6}, :ok, 2)
      ]

      s = s |> fold(calls) |> fold(results) |> ask()
      %{session: fold(s, [answer({"main", 11}, "nine"), Entry.input_received("m2", "ten")])}
    end

    test "takes the place of the messages up to a position", %{session: s} do
      compacted = fold(s, [DefaultLoop.compacted({"main", 8}, "so far")])
      summary = %{role: :user, position: {"main", 8}, content: "so far", summary: true}
      assert [^summary, answer, %{position: {"main", 13}}] = compacted.assigns.messages
      # The model gave that one with the old messages in view.
      assert %{position: {"main", 12}, before_summary: true} = answer
      assert compacted.private == put_in(s.private, [DefaultLoop, :summed_up], {"main", 14})

      # The next one stands for it as well.
      s = compacted |> ask() |> fold([answer({"main", 17}, "thirteen")])
      s = fold(s, [DefaultLoop.compacted({"main", 14}, "all of it")])

      assert [%{position: {"main", 13}, content: "all of it"}, %{position: {"main", 18}} = answer] =
               s.assigns.messages

      assert answer.before_summary
    end

    test "is known to the answers after it, but for one that was asked for before", context do
      s = context.session |> ask() |> fold([DefaultLoop.compacted({"main", 8}, "so far")])
      s = s |> fold([answer({"main", 16}, "late"), Entry.input_received("m3", "more")]) |> ask()
      s = fold(s, [answer(tip(s), "new")])

      answers = for %{role: :assistant} = message <- s.assigns.messages, do: message
      assert [%{content: %{text: "nine"}}, late, new] = answers
      assert %{content: %{text: "late"}, before_summary: true} = late
      assert %{content: %{text: "new"}} = new
      refute is_map_key(new, :before_summary)
    end

    test "doesn't tear an answer from the results of its tools", %{session: s} do
      for number <- 4..7 do
        upto = {"main", number}

        assert {[%{position: {"main", 1}}], [%{position: {"main", 4}} | _later]} =
                 DefaultLoop.split_messages(s, upto)

        s = fold(s, [DefaultLoop.compacted(upto, "so far")])
        left = for number <- [1, 4, 7, 8, 12, 13], do: {"main", number}
        assert Enum.map(s.assigns.messages, & &1.position) == left
        assert hd(s.assigns.messages).content == "so far"
      end
    end

    test "leaves an answer whose tool still runs in the background" do
      s = [DefaultLoop] |> Fold.new() |> fold([Entry.input_received("m1", "one")]) |> ask()
      s = fold(s, [answer({"main", 3}, "three", [{"server", %{}}])])
      {:ok, [server]} = next(s)
      # Somebody else's is no reason to keep anything.
      others = Entry.call_requested("tests", %{}, source: SomePlugin)

      s =
        s
        |> fold([
          server,
          Entry.call_deferred({"main", 5}),
          others,
          Entry.call_deferred({"main", 7})
        ])
        |> ask()

      s = s |> fold([answer({"main", 11}, "nine")]) |> fold([Entry.input_received("m2", "ten")])
      s = s |> ask() |> fold([answer({"main", 16}, "twelve")])

      compacted = fold(s, [DefaultLoop.compacted({"main", 13}, "so far")])

      assert [
               %{position: {"main", 13}, summary: true},
               %{position: {"main", 4}},
               %{position: {"main", 6}},
               %{position: {"main", 17}}
             ] =
               compacted.assigns.messages

      # Once it is over, the next summary includes it.
      s =
        compacted
        |> fold([Entry.call_finished({"main", 5}, :ok, :down)])
        |> ask()
        |> fold([answer({"main", 22}, "")])

      s = fold(s, [DefaultLoop.compacted({"main", 22}, "all")])
      assert [%{content: "all"}, %{position: {"main", 23}}] = s.assigns.messages
    end

    test "leaves what the model hasn't seen", %{session: s} do
      beyond = fold(s, [DefaultLoop.compacted({"main", 13}, "so far")])

      assert [
               %{summary: true, position: {"main", 8}},
               %{position: {"main", 12}},
               %{position: {"main", 13}}
             ] =
               beyond.assigns.messages

      assert next_run(beyond) == :run

      # Also while it is being asked. If it fails, the input is still there.
      s = s |> ask() |> fold([DefaultLoop.compacted({"main", 13}, "so far")])
      assert List.last(s.assigns.messages).content == "ten"

      s =
        fold(s, [
          Entry.call_finished({"main", 16}, :error, :overloaded),
          DefaultLoop.retract_input("m2")
        ])

      assert Enum.map(s.assigns.messages, & &1.position) == [{"main", 8}, {"main", 12}]
      assert s |> over(:failed, {:model_failed, :overloaded}) |> next() == :pass
    end

    test "that comes too late, or is of nothing, changes nothing", %{session: s} do
      compacted = fold(s, [DefaultLoop.compacted({"main", 8}, "so far")])
      late = fold(compacted, [DefaultLoop.compacted({"main", 4}, "a part of it")])
      assert late.assigns == compacted.assigns

      # The second isn't there, or not yet.
      for upto <- [{"main", 0}, {"main", 1_000}],
          do: assert(fold(s, [DefaultLoop.compacted(upto, "")]).assigns == s.assigns)

      empty = Fold.new([DefaultLoop])
      assert fold(empty, [DefaultLoop.compacted({"main", 1}, "")]).assigns == %{}
    end
  end

  describe "a call that isn't part of the conversation" do
    test "is not there, and doesn't wake the model", %{session: s} do
      s =
        s
        |> fold([Entry.input_received("m1", "hi")])
        |> ask()
        |> fold([answer({"main", 3}, "hello")])

      hidden = Entry.call_requested("compact", %{}, source: SomePlugin, message: false)

      after_it =
        fold(s, [
          hidden,
          Entry.call_deferred({"main", 5}),
          Entry.call_finished({"main", 5}, :ok, "so far")
        ])

      assert after_it.assigns == s.assigns
      assert next_run(after_it) == :pass
    end

    test "is none that the model asked for", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask()
      s = fold(s, [answer({"main", 3}, "", [{"search", %{}}])])
      {:ok, [call]} = next(s)

      s =
        fold(s, [
          put_in(call.data.meta[:message], false),
          Entry.call_finished({"main", 5}, :ok, 1)
        ])

      assert %{role: :tool, name: "search"} = List.last(s.assigns.messages)
    end
  end

  defp fold(session, entries), do: Fold.apply_entries(session, [DefaultLoop], entries)
  defp next(session), do: session |> Session.view(DefaultLoop) |> DefaultLoop.propose()

  defp check(session, entry),
    do: session |> Session.view(DefaultLoop) |> DefaultLoop.check_entry(entry)

  defp prepare(session, entry),
    do: session |> Session.view(DefaultLoop) |> DefaultLoop.prepare_entry(entry)

  defp write(session, entry), do: fold(session, [prepare(session, entry)])

  # Writes the model request the loop asks for, in the next Run if this one had its own.
  defp ask(session) do
    case next(session) do
      :run -> session |> start() |> ask()
      :pass -> session |> over() |> ask()
      {:ok, [%{data: %{tool: "model"}} = request]} -> fold(session, [request])
    end
  end

  defp start(session, kind \\ :model), do: fold(session, [Entry.run_started(kind, false)])

  defp over(session, status \\ :completed, reason \\ nil),
    do: fold(session, [Entry.run_finished(session.run.id, status, reason)])

  # What comes after the Run, which has nothing left to do.
  defp next_run(session) do
    assert next(session) == :pass
    session |> over() |> next()
  end

  # The second has the name of an entry of the loop, but not its data.
  defp customs_of_others do
    [
      Entry.custom_recorded("paused", nil),
      Entry.custom_recorded("retract_input", "m1"),
      Entry.custom_recorded("compacted", %{upto: nil, summary: "all"}),
      Entry.custom_recorded("model", %{input_id: "m1", tools: []})
    ]
  end

  defp fail(session) do
    session = ask(session)
    fold(session, [Entry.call_finished(tip(session), :error, :overloaded)])
  end

  # The position of the last entry.
  defp tip(session), do: {session.line, session.number}

  defp answer(call_id, text, tools \\ []) do
    tools = for {name, args} <- tools, do: %{name: name, args: args}
    Entry.call_finished(call_id, :ok, %{text: text, tools: tools})
  end
end
