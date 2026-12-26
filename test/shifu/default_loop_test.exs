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
      assert {:ok, [request]} = next(s)
      assert %{tool: "model", args: args, source: DefaultLoop, meta: meta} = request.data
      assert {args, meta} == {%{}, %{}}

      s = fold(s, [request])
      assert next(s) == {:wait, :calls}

      s = fold(s, [answer(2, "hello")])
      assert next(s) == {:ok, [Entry.run_finished(:done)]}

      s = fold(s, [Entry.run_finished(:done)])
      assert next(s) == :pass

      assert s.assigns.messages == [
               %{role: :user, position: 1, content: "hi"},
               %{
                 role: :assistant,
                 position: 3,
                 request: 2,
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
        written = write(s, Entry.call_finished(2, :ok, given))
        assert List.last(written.assigns.messages).content == answer

        case next(written) do
          {:ok, [%{data: %{tool: "read"}}]} -> assert answer.tools == [tool]
          {:ok, [%{type: :run_finished}]} -> assert answer.tools == []
        end
      end
    end

    test "leaves what other calls return as it is", %{session: s} do
      s = fold(s, [Entry.call_requested("model", %{}, source: Other)])
      entry = Entry.call_finished(1, :ok, %{id: 1})
      assert prepare(s, entry) == entry
    end

    test "uses the arguments from the options" do
      plugins = [{DefaultLoop, model_params: %{model: "large"}}]

      s =
        plugins
        |> Fold.new()
        |> Fold.apply_entries(plugins, [Entry.input_received("m1", "hi")])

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
        |> fold([Entry.input_received("m2", "and another thing"), answer(2, "hello")])
        |> ask()

      assert next(s) == {:wait, :calls}

      s = fold(s, [answer(5, "sure")])
      assert next(s) == {:ok, [Entry.run_finished(:done)]}
    end

    test "waits for the foreground calls of other plugins", %{session: s} do
      s =
        fold(s, [
          Entry.input_received("m1", "hi"),
          Entry.call_requested("lint", %{}, source: SomePlugin)
        ])

      assert next(s) == {:wait, :calls}
    end

    test "leaves custom entries of others alone, whatever it is waiting for", %{session: s} do
      input = fold(s, [Entry.input_received("m1", "fix it")])
      requested = ask(input)
      todo = fold(requested, [answer(2, "", [{"edit", %{}}])])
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

  describe "a request that fails" do
    test "is sent again, up to three times in a row", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> fail() |> fail()
      # Lost with its node.
      s = ask(s)
      s = fold(s, [Entry.call_finished(s.position, :unknown, :lost)])
      assert {:ok, [_request]} = next(s)

      s = fail(s)
      assert next(s) == {:wait, :model_failed}

      s = fold(s, [Entry.input_received("m2", "are you there?")])
      assert next(s) == {:wait, :model_failed}
      assert Enum.map(s.assigns.messages, & &1.role) == [:user, :user]
    end

    test "is not sent again if it was denied, only if its answer was", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask()

      denied = fold(s, [Entry.call_finished(2, :denied, :no_budget)])
      assert next(denied) == {:wait, :model_failed}
      assert {:ok, [_request]} = denied |> fold([DefaultLoop.retry_model()]) |> next()

      refused = Entry.call_finished(2, :result_denied, %{was: :ok, reason: :secret})
      assert {:ok, [_request]} = s |> fold([refused]) |> next()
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
        failed = write(s, Entry.call_finished(2, :ok, wrong))
        assert {:ok, [%{data: %{tool: "model"}}]} = next(failed)
        assert failed.private[DefaultLoop].failures == 1
        assert Enum.map(failed.assigns.messages, & &1.role) == [:user]
      end

      # Nor does a failure become an answer by what is in it.
      failed = write(s, Entry.call_finished(2, :error, %{text: "too long", tools: []}))
      assert failed.private[DefaultLoop].failures == 1
    end

    test "is counted from zero after an answer", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> fail() |> fail() |> ask()

      s =
        s
        |> fold([answer(s.position, "hello"), Entry.input_received("m2", "thanks")])
        |> fail()
        |> fail()
        |> fail()

      assert {:ok, [_request]} = next(s)
    end

    test "is counted from zero in the next Run", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> fail() |> fail() |> fail() |> fail()

      s =
        fold(s, [
          Entry.stop_requested(:run, "s1"),
          Entry.run_finished(:stopped),
          Entry.input_received("m2", "try again")
        ])

      assert {:ok, [_request]} = next(s)
    end

    test "is counted from zero when the application says so", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> fail() |> fail() |> fail() |> fail()
      assert {:ok, [_request]} = s |> fold([DefaultLoop.retry_model()]) |> next()
    end

    test "is sent again as often as configured" do
      s = Fold.new([{DefaultLoop, max_retries: 0}])

      assert s |> fold([Entry.input_received("m1", "hi")]) |> fail() |> next() ==
               {:wait, :model_failed}
    end
  end

  describe "the delay after a failure" do
    setup do
      s = Fold.new([{DefaultLoop, retry_delay: 60_000}])
      %{session: s |> fold([Entry.input_received("m1", "hi")]) |> ask()}
    end

    test "is counted from the time of the failure", %{session: s} do
      now = DateTime.utc_now()

      assert {:wait, :retry_delay, [after: wait]} = s |> fail_at(DateTime.add(now, -20)) |> next()
      assert wait in 1..40_000

      assert {:ok, [_request]} = s |> fail_at(DateTime.add(now, -60)) |> next()
    end

    test "is skipped when the clock was set back", %{session: s} do
      an_hour_ahead = DateTime.add(DateTime.utc_now(), 3600)
      assert {:ok, [_request]} = s |> fail_at(an_hour_ahead) |> next()
    end

    test "ends when the application asks for it", %{session: s} do
      s = fail_at(s, DateTime.utc_now())
      assert {:wait, :retry_delay, _opts} = next(s)
      assert {:ok, [_request]} = s |> fold([DefaultLoop.retry_model()]) |> next()
    end
  end

  describe "tools" do
    setup %{session: s} do
      %{session: s |> fold([Entry.input_received("m1", "fix it")]) |> ask()}
    end

    test "are created as the model asked for them, and their results go back", %{session: s} do
      s = fold(s, [answer(2, nil, [{"read", %{"path" => "a"}}, {"read", %{"path" => "b"}}])])

      assert {:ok, [first, second]} = next(s)
      assert first == Entry.call_requested("read", %{"path" => "a"}, source: {3, 1})
      assert second == Entry.call_requested("read", %{"path" => "b"}, source: {3, 2})

      s = fold(s, [first, second, Entry.call_finished(5, :ok, "B")])
      assert next(s) == {:wait, :calls}

      s = fold(s, [Entry.call_finished(4, :error, :enoent)])
      assert {:ok, [%{data: %{tool: "model"}}]} = next(s)

      assert Enum.drop(s.assigns.messages, 2) == [
               %{
                 role: :tool,
                 position: 6,
                 source: {3, 2},
                 name: "read",
                 content: {:ok, "B"},
                 note: nil
               },
               %{
                 role: :tool,
                 position: 7,
                 source: {3, 1},
                 name: "read",
                 content: {:error, :enoent},
                 note: nil
               }
             ]
    end

    test "that are held back are proposed again", %{session: s} do
      s = fold(s, [answer(2, nil, [{"edit", %{}}, {"deploy", %{}}])])
      assert {:ok, [edit, deploy]} = next(s)

      s = fold(s, [edit])
      assert next(s) == {:ok, [deploy]}

      s = fold(s, [Entry.call_finished(4, :ok, "done"), Entry.input_received("m2", "hurry")])
      assert next(s) == {:ok, [deploy]}
    end

    test "that are denied give the model the reason", %{session: s} do
      s = fold(s, [answer(2, nil, [{"deploy", %{}}])])
      assert {:ok, [deploy]} = next(s)

      s = fold(s, [deploy, Entry.call_finished(4, :denied, :not_today)])

      assert {:ok, [%{data: %{tool: "model"}}]} = next(s)
      assert List.last(s.assigns.messages).content == {:denied, :not_today}
    end

    test "are denied unless they are for the model", %{session: s} do
      s = %{
        s
        | tools: %{
            "read" => %{description: "Reads a file.", input_schema: %{}, output_schema: %{}}
          }
      }

      s = fold(s, [answer(2, nil, [{"read", %{}}, {"slack_post", %{}}])])
      assert {:ok, [read, post]} = next(s)

      assert check(s, read) == :ok
      assert check(s, post) == {:deny, :unknown_tool}
      assert check(s, Entry.call_requested("slack_post", %{}, source: SomePlugin)) == :ok
      assert check(s, Entry.call_requested("slack_post", %{}, source: {SomePlugin, 1})) == :ok
    end

    test "may be called like the model", %{session: s} do
      s = fold(s, [answer(2, nil, [{"model", %{}}])])
      assert {:ok, [tool]} = next(s)

      s = fold(s, [tool, Entry.call_finished(4, :ok, "not an answer")])

      assert {:ok, [%{data: %{source: DefaultLoop}}]} = next(s)
      assert %{role: :tool, source: {3, 1}, name: "model"} = List.last(s.assigns.messages)
    end

    test "of other plugins are news as well", %{session: s} do
      lint = Entry.call_requested("lint", %{}, source: SomePlugin)
      s = fold(s, [answer(2, "done"), lint, Entry.call_finished(4, :ok, ["unused variable"])])

      assert {:ok, [%{data: %{tool: "model"}}]} = next(s)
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
      session = fold(session, [answer(session.position, nil, [{tool, args}])])
      {:ok, [call]} = next(session)
      verdict = check(session, call)
      call_id = session.position + 1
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
      asked = s |> fold([answer(s.position, "no"), Entry.input_received("m2", "again")]) |> ask()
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
      done = Entry.call_finished(s.position + 1, :ok, "done")
      s = s |> fold([format, done, answer(s.position, "let me see")]) |> ask()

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
        DefaultLoop.compacted(3, "They said hi."),
        DefaultLoop.retry_model()
      ]

      by = fn entry, who -> put_in(entry.data.by, who) end

      log =
        capture_log(fn ->
          for entry <- right, who <- [:app, Other], do: assert(check(s, by.(entry, who)) == :ok)
        end)

      refute log =~ "Other wrote"

      wrong = [
        {"retract_input", [nil, "m1", [], [input_id: "m1"], %{}, %{id: "m1"}]},
        {"retract_input", [%{input_id: "m1", why: "typo"}, %{"input_id" => "m1"}]},
        {"compacted", [nil, "all", %{upto: 3}, %{summary: "all"}, %{upto: 3, summary: nil}]},
        {"compacted", [%{upto: "3", summary: "all"}, %{upto: 3, summary: "all", keep: 1}]}
      ]

      for {name, datas} <- wrong, data <- datas do
        entry = Entry.custom(name, data)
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
        |> fold([answer(2, nil, [{"tests", %{}}])])

      {:ok, tools} = next(s)
      %{session: fold(s, tools)}
    end

    test "show the model a note first, and their result opens a new Run", %{session: s} do
      s = s |> fold([Entry.call_deferred(4, %{note: "job 7"})]) |> ask()
      assert %{source: {3, 1}, content: {:running, "job 7"}} = List.last(s.assigns.messages)

      s = fold(s, [answer(6, "they are running")])
      assert next(s) == {:ok, [Entry.run_finished(:done)]}

      s = fold(s, [Entry.run_finished(:done)])
      assert next(s) == :pass

      s = fold(s, [Entry.call_finished(4, :ok, "2 failures")])
      assert s.run == nil
      assert {:ok, [%{data: %{tool: "model"}}]} = next(s)
      assert %{source: {3, 1}, content: {:ok, "2 failures"}} = List.last(s.assigns.messages)
    end

    test "with wake: false don't wake the model", %{session: s} do
      s = s |> fold([Entry.call_deferred(4, %{wake: false})]) |> ask()

      s =
        fold(s, [
          answer(6, "they are running"),
          Entry.run_finished(:done),
          Entry.call_finished(4, :ok, "2 failures")
        ])

      assert next(s) == :pass
      assert List.last(s.assigns.messages).content == {:ok, "2 failures"}
    end

    test "of others that don't want to wake the model, don't when they get there", context do
      call = &Entry.call_requested("tests", %{}, [source: &1] ++ &2)
      # Its own answer is what the model has seen last.
      s = ask(fold(context.session, [Entry.call_finished(4, :ok, "passed")]))
      s = fold(s, [answer(6, "done")])
      id = s.position + 1

      for {source, opts, moved, news?} <- [
            {{:app, "a"}, [wake: false], %{}, false},
            {SomePlugin, [wake: false], %{}, false},
            {SomePlugin, [], %{wake: false}, false},
            {SomePlugin, [], %{}, true},
            # The model waits for that one.
            {{3, 2}, [wake: false], %{}, true},
            {{3, 2}, [], %{wake: false}, true}
          ] do
        after_it = fold(s, [call.(source, opts), Entry.call_deferred(id, moved)])
        assert %{content: {:running, nil}} = List.last(after_it.assigns.messages)
        assert {:ok, [%{type: type}]} = next(after_it)
        assert type == if(news?, do: :call_requested, else: :run_finished)
      end
    end

    test "can't be model requests", %{session: s} do
      assert check(s, Entry.call_deferred(4)) == :ok
      assert check(s, Entry.input_received("m2", "hi")) == :ok

      s = s |> fold([Entry.call_finished(4, :ok, "passed")]) |> ask()
      deferred = Entry.call_deferred(s.position)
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
          answer(2, nil, [{"edit", %{}}, {"deploy", %{}}]),
          Entry.call_requested("edit", %{}, source: {3, 1}),
          Entry.stop_requested(:run, "s1"),
          Entry.call_finished(4, :cancelled, nil),
          Entry.run_finished(:stopped)
        ])

      assert next(s) == :pass

      assert Enum.drop(s.assigns.messages, 2) == [
               %{
                 role: :tool,
                 position: 5,
                 source: {3, 2},
                 name: "deploy",
                 content: {:cancelled, nil},
                 note: "It never started."
               },
               %{
                 role: :tool,
                 position: 6,
                 source: {3, 1},
                 name: "edit",
                 content: {:cancelled, nil},
                 note: "It was stopped. Part of it may have been done."
               }
             ]
    end

    test "ends the request, and an input that comes later starts again", %{session: s} do
      s = fold(s, [Entry.stop_requested(:run, "s1"), Entry.call_finished(2, :cancelled, nil)])
      assert s |> fold([Entry.run_finished(:stopped)]) |> next() == :pass

      s =
        s
        |> fold([Entry.input_received("m2", "wait"), Entry.run_finished(:stopped)])
        |> ask()

      assert Enum.map(s.assigns.messages, & &1.content) == ["fix it", "wait"]
    end

    test "leaves background calls alone, and their result opens the next Run", %{session: s} do
      s =
        s
        |> fold([
          answer(2, nil, [{"tests", %{}}]),
          Entry.call_requested("tests", %{}, source: {3, 1}),
          Entry.call_deferred(4)
        ])
        |> ask()
        |> fold([
          Entry.stop_requested(:run, "s1"),
          Entry.call_finished(4, :ok, "2 failures"),
          Entry.call_finished(6, :cancelled, nil),
          Entry.run_finished(:stopped)
        ])

      assert s.run == nil
      assert %{content: {:ok, "2 failures"}} = List.last(ask(s).assigns.messages)
    end

    test "that an answer overtakes doesn't start its tools", %{session: s} do
      s =
        fold(s, [
          Entry.stop_requested(:run, "s1"),
          answer(2, nil, [{"edit", %{}}]),
          Entry.run_finished(:stopped)
        ])

      assert next(s) == :pass
      assert %{source: {4, 1}, content: {:cancelled, nil}} = List.last(s.assigns.messages)
    end

    test "of the request alone finishes the Run and is not a failure", %{session: s} do
      s = s |> fold([Entry.call_finished(2, :error, :overloaded)]) |> fail() |> ask()
      id = s.position
      s = fold(s, [Entry.stop_requested(id, "s1"), Entry.call_finished(id, :cancelled, nil)])

      assert s.private[DefaultLoop].failures == 2
      assert next(s) == {:ok, [Entry.run_finished(:done)]}
      assert {:ok, [_request]} = s |> fold([Entry.input_received("m2", "go on")]) |> next()
    end

    test "of one tool lets the Run go on", %{session: s} do
      s =
        fold(s, [
          answer(2, nil, [{"edit", %{}}]),
          Entry.call_requested("edit", %{}, source: {3, 1}),
          Entry.stop_requested(4, "s1"),
          Entry.call_finished(4, :cancelled, nil)
        ])

      assert {:ok, [%{data: %{tool: "model"}}]} = next(s)
    end

    test "of a background call doesn't wake the model", %{session: s} do
      s =
        s
        |> fold([
          answer(2, nil, [{"server", %{}}]),
          Entry.call_requested("server", %{}, source: {3, 1}),
          Entry.call_deferred(4)
        ])
        |> ask()

      s =
        fold(s, [
          answer(6, "it is up"),
          Entry.run_finished(:done),
          Entry.stop_requested(4, "s1"),
          Entry.call_finished(4, :cancelled, nil)
        ])

      assert next(s) == :pass
      assert %{source: {3, 1}, content: {:cancelled, nil}} = List.last(s.assigns.messages)
    end
  end

  describe "retracting an input" do
    setup %{session: s} do
      %{session: fold(s, [Entry.input_received("m1", "delete everything")])}
    end

    test "that the model has not seen makes it as if it never came", %{session: s} do
      s = fold(s, [DefaultLoop.retract_input("m1")])

      assert s.assigns.messages == []
      assert next(s) == {:ok, [Entry.run_finished(:done)]}
    end

    test "leaves the others alone", %{session: s} do
      s = fold(s, [Entry.input_received("m2", "hi"), DefaultLoop.retract_input("m1")])

      assert [%{content: "hi"}] = s.assigns.messages
      assert {:ok, [_request]} = next(s)
    end

    test "that the model has seen changes nothing", %{session: s} do
      s = s |> ask() |> fold([answer(2, "done")])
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
      assert [%{position: 1}] = s.assigns.messages

      answered = fold(s, [answer(2, "done")])
      assert [%{role: :user}, %{role: :assistant}] = answered.assigns.messages

      failed = fold(s, [Entry.call_finished(2, :error, :overloaded)])
      assert failed.assigns.messages == []
      assert next(failed) == {:ok, [Entry.run_finished(:done)]}
    end

    test "works for one that arrived while the model was busy", %{session: s} do
      s =
        s
        |> ask()
        |> fold([
          Entry.input_received("m2", "wait"),
          DefaultLoop.retract_input("m2"),
          answer(2, "done")
        ])

      assert [%{position: 1}, %{role: :assistant}] = s.assigns.messages
      assert next(s) == {:ok, [Entry.run_finished(:done)]}
    end

    test "works for one that a stop left behind", %{session: s} do
      s =
        fold(s, [
          Entry.stop_requested(:run, "s1"),
          Entry.run_finished(:stopped),
          DefaultLoop.retract_input("m1")
        ])

      assert s.assigns.messages == []
      assert next(s) == :pass
    end
  end

  describe "a summary" do
    # 1 "one", 2 request, 3 asks for a and b, 6 and 7 their results, 8 request,
    # 9 "nine", 10 "ten"
    setup %{session: s} do
      s = s |> fold([Entry.input_received("m1", "one")]) |> ask()
      s = fold(s, [answer(2, "three", [{"a", %{}}, {"b", %{}}])])
      {:ok, calls} = next(s)
      results = [Entry.call_finished(4, :ok, 1), Entry.call_finished(5, :ok, 2)]
      s = s |> fold(calls) |> fold(results) |> ask()
      %{session: fold(s, [answer(8, "nine"), Entry.input_received("m2", "ten")])}
    end

    test "takes the place of the messages up to a position", %{session: s} do
      compacted = fold(s, [DefaultLoop.compacted(7, "so far")])
      summary = %{role: :user, position: 7, content: "so far", summary: true, since: 11}
      assert [^summary, %{position: 9}, %{position: 10}] = compacted.assigns.messages
      assert compacted.private == s.private

      # The next one stands for it as well.
      s = compacted |> ask() |> fold([answer(12, "thirteen")])
      s = fold(s, [DefaultLoop.compacted(11, "all of it")])

      assert [%{position: 10, content: "all of it"}, %{position: 13}] = s.assigns.messages
    end

    test "doesn't tear an answer from the results of its tools", %{session: s} do
      for upto <- 3..6 do
        assert {[%{position: 1}], [%{position: 3} | _later]} =
                 DefaultLoop.split_messages(s, upto)

        s = fold(s, [DefaultLoop.compacted(upto, "so far")])
        assert Enum.map(s.assigns.messages, & &1.position) == [1, 3, 6, 7, 9, 10]
        assert hd(s.assigns.messages).content == "so far"
      end
    end

    test "leaves an answer whose tool still runs in the background" do
      s = [DefaultLoop] |> Fold.new() |> fold([Entry.input_received("m1", "one")]) |> ask()
      s = fold(s, [answer(2, "three", [{"server", %{}}])])
      {:ok, [server]} = next(s)
      # Somebody else's is no reason to keep anything.
      others = Entry.call_requested("tests", %{}, source: SomePlugin)
      s = s |> fold([server, Entry.call_deferred(4), others, Entry.call_deferred(6)]) |> ask()
      s = s |> fold([answer(8, "nine")]) |> fold([Entry.input_received("m2", "ten")])
      s = s |> ask() |> fold([answer(11, "twelve")])

      compacted = fold(s, [DefaultLoop.compacted(10, "so far")])

      assert [%{position: 10, summary: true}, %{position: 3}, %{position: 5}, %{position: 12}] =
               compacted.assigns.messages

      # Once it is over, the next summary includes it.
      s =
        compacted |> fold([Entry.call_finished(4, :ok, :down)]) |> ask() |> fold([answer(15, "")])

      s = fold(s, [DefaultLoop.compacted(15, "all")])
      assert [%{content: "all"}, %{position: 16}] = s.assigns.messages
    end

    test "leaves what the model hasn't seen", %{session: s} do
      beyond = fold(s, [DefaultLoop.compacted(1_000, "so far")])

      assert [%{summary: true, position: 7}, %{position: 9}, %{position: 10}] =
               beyond.assigns.messages

      assert {:ok, [%{data: %{tool: "model"}}]} = next(beyond)

      # Also while it is being asked. If it fails, the input is still there.
      s = s |> ask() |> fold([DefaultLoop.compacted(10, "so far")])
      assert List.last(s.assigns.messages).content == "ten"
      s = fold(s, [Entry.call_finished(11, :error, :overloaded), DefaultLoop.retract_input("m2")])
      assert Enum.map(s.assigns.messages, & &1.position) == [7, 9]
      assert next(s) == {:ok, [Entry.run_finished(:done)]}
    end

    test "that comes too late, or is of nothing, changes nothing", %{session: s} do
      compacted = fold(s, [DefaultLoop.compacted(7, "so far")])
      late = fold(compacted, [DefaultLoop.compacted(3, "a part of it")])
      assert late.assigns == compacted.assigns

      for upto <- [-1, 0],
          do: assert(fold(s, [DefaultLoop.compacted(upto, "")]).assigns == s.assigns)

      empty = Fold.new([DefaultLoop])
      assert fold(empty, [DefaultLoop.compacted(1, "")]).assigns == %{}
    end
  end

  describe "a call that isn't part of the conversation" do
    test "is not there, and doesn't wake the model", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask() |> fold([answer(2, "hello")])
      hidden = Entry.call_requested("compact", %{}, source: SomePlugin, message: false)
      after_it = fold(s, [hidden, Entry.call_deferred(4), Entry.call_finished(4, :ok, "so far")])

      assert after_it.assigns == s.assigns
      assert next(after_it) == {:ok, [Entry.run_finished(:done)]}
    end

    test "is none that the model asked for", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask()
      s = fold(s, [answer(2, "", [{"search", %{}}])])
      {:ok, [call]} = next(s)
      s = fold(s, [put_in(call.data.meta[:message], false), Entry.call_finished(4, :ok, 1)])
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

  # Writes the model request the loop asks for.
  defp ask(session) do
    assert {:ok, [%{data: %{tool: "model"}} = request]} = next(session)
    fold(session, [request])
  end

  # The second has the name of an entry of the loop, but not its data.
  defp customs_of_others do
    [
      Entry.custom("paused", nil),
      Entry.custom("retract_input", "m1"),
      Entry.custom("compacted", %{upto: nil, summary: "all"}),
      Entry.custom("model", %{input_id: "m1", tools: []})
    ]
  end

  defp fail(session) do
    session = ask(session)
    fold(session, [Entry.call_finished(session.position, :error, :overloaded)])
  end

  # Shifu.Fold gives every entry the same time, so the kernel's steps are here.
  defp fail_at(session, at) do
    entry =
      session.position
      |> Entry.call_finished(:error, :overloaded)
      |> Entry.put_position(session.position + 1, at)

    session = Session.record(session, entry)
    view = session |> Session.view(DefaultLoop) |> DefaultLoop.apply_entry(entry)
    Session.merge(session, DefaultLoop, view)
  end

  defp answer(call_id, text, tools \\ []) do
    tools = for {name, args} <- tools, do: %{name: name, args: args}
    Entry.call_finished(call_id, :ok, %{text: text, tools: tools})
  end
end
