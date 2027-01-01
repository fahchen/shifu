defmodule Shifu.Plugins.ForkingTest do
  @moduledoc "`Shifu.Plugins.Forking`: the model marks a point and goes back."

  use Shifu.SessionCase, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Plugins.Forking
  alias Shifu.PluginCrash

  # What it does is up to the test.
  defmodule Gatekeeper do
    use Shifu.Scripted, only: [:prepare_entry, :check_entry]
  end

  defmodule Late do
    use Shifu.Scripted, only: []
  end

  setup context do
    test = self()
    script = start_supervised!({Agent, fn -> [] end}, id: :script)
    runs = start_supervised!({Agent, fn -> [] end}, id: :runs)

    # Answers with what is next in the script, and says nothing more after it.
    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      send(test, {:asked, messages})

      next =
        Agent.get_and_update(script, fn
          [] -> {[], []}
          [next | rest] -> {next, rest}
        end)

      # A held answer is not there before the test says so.
      tools =
        case next do
          {:held, tools} ->
            send(test, {:answering, self()})

            receive do
              :go -> tools
            end

          tools ->
            tools
        end

      {:ok, %{text: "ok", tools: for({name, args} <- tools, do: %{name: name, args: args})}}
    end

    run = fn name ->
      fn _args, _context ->
        Agent.update(runs, &[name | &1])
        {:ok, "#{name} done"}
      end
    end

    wait = fn _args, _context ->
      send(test, {:running, self()})

      receive do
        :go -> {:ok, "waited"}
      end
    end

    jump = fn %{"to" => to}, _context -> {:rewind, to, "jumped"} end

    # A rewind that waits until the test lets it return.
    back = fn %{"summary" => summary}, _context ->
      send(test, {:back, summary, self()})

      receive do
        :go -> {:rewind, :last_input, summary}
      end
    end

    toolbox = %{
      "model" => [run: model],
      "search" => [run: run.("search")],
      "edit" => [run: run.("edit")],
      "wait" => [run: wait],
      "later" => [run: wait, background: true],
      "jump" => [run: jump, output_schema: %{type: "string"}],
      "back" => [run: back]
    }

    Map.merge(context, %{script: script, runs: runs, toolbox: toolbox})
  end

  defp open_session(context, plugins \\ [Forking, DefaultLoop], opts \\ []),
    do: start(context, [plugins: plugins, toolbox: context.toolbox] ++ opts)

  defp script(context, answers), do: Agent.update(context.script, fn _old -> answers end)

  defp mark(name), do: {"mark", %{"name" => name}}
  defp rewind(summary), do: {"rewind", %{"summary" => summary}}
  defp rewind(summary, to), do: {"rewind", %{"summary" => summary, "to" => to}}

  # Sends an input and waits until the Run it opens is over.
  defp say(context, session, id, text) do
    :ok = send_and_wait(session, id, text)
    over(context, session)
  end

  # No Run is open between two that follow from each other either.
  defp over(context, _session), do: await_idle(context)

  defp session(context), do: rest(context).runtime.kernel.session
  defp messages(context), do: session(context).assigns.messages

  defp ran(context), do: context.runs |> Agent.get(& &1) |> Enum.reverse()

  defp went_back(context), do: Enum.count(all_entries(context), &(&1.type == :thread_rewound))

  defp position_of(context, fun),
    do: context |> all_entries() |> Enum.find(fun) |> Entry.position()

  # The outcomes and values of the calls of a tool, also of those that were left.
  defp outcomes(context, tool) do
    entries = all_entries(context)

    ids =
      for %{type: :call_requested, data: %{tool: ^tool}} = entry <- entries,
          do: Entry.position(entry)

    for %{type: :call_finished, data: data} <- entries,
        data.call_id in ids,
        do: {data.outcome, data.value}
  end

  # What the model was told of the last call of a tool that is still in the conversation.
  defp told(context, tool) do
    %{content: content} =
      context |> messages() |> Enum.filter(&(&1[:name] == tool)) |> List.last()

    content
  end

  defp users(context),
    do: for(%{role: :user, content: content} <- messages(context), do: content)

  describe "without the plugin" do
    test "the model has none of the tools", context do
      session = open_session(context, [DefaultLoop])
      :ok = say(context, session, "m1", "one")
      tools = Map.keys(session(context).tools)
      assert Enum.filter(tools, &(&1 in ["fork", "mark", "rewind"])) == []
    end
  end

  describe "rewind" do
    test "goes back to right after the last input, and the Run goes on", context do
      session = open_session(context)
      script(context, [[{"search", %{}}], [rewind("found nothing")]])

      :ok = say(context, session, "m1", "look")

      assert [input] =
               Enum.filter(
                 all_entries(context),
                 &(&1.type == :input_received and &1.data.input_id == "m1")
               )

      {before, [rewound, left, started, said | _rest]} =
        Enum.split_while(all_entries(context), &(&1.type != :thread_rewound))

      [outcome, ended] = Enum.take(before, -2)

      assert %{type: :call_finished, data: %{outcome: :ok, value: %{rewound_to: to}}} = outcome
      assert to == Entry.position(input)
      assert %{type: :thread_rewound, data: %{from: ^to, rewind_id: nil}} = rewound
      # The Run it was asked for in, and the one that was open there.
      assert %{type: :run_finished, data: %{status: :completed}} = ended
      assert %{type: :run_finished, data: %{status: :cancelled, reason: :rewound}} = left
      assert %{type: :run_started, data: %{kind: :model, fresh: false}} = started
      assert %{type: :input_received, data: data} = said
      assert data.input_id == {:rewind, outcome.data.call_id}
      assert data.meta == %{rewound_to: to}

      assert data.content ==
               "found nothing\n\nThese tools ran in the part that was left behind: search. " <>
                 "What they changed, such as files, has not been taken back."

      assert users(context) == ["look", data.content]
      assert [%{role: :user}, %{role: :user}, %{role: :assistant}] = messages(context)
      assert ran(context) == ["search"]

      assert [%{type: :run_finished, data: %{status: :completed}} | _earlier] =
               Enum.reverse(all_entries(context))

      assert Enum.count(all_entries(context), &(&1.type == :run_finished)) == 4
    end

    test "says nothing of tools if none ran", context do
      session = open_session(context)
      script(context, [[rewind("nothing to see")]])
      :ok = say(context, session, "m1", "look")
      assert users(context) == ["look", "nothing to see"]
    end

    test "takes the last input of the user, not what an earlier rewind has left", context do
      session = open_session(context)
      script(context, [[rewind("first")], [rewind("second")]])
      :ok = say(context, session, "m1", "look")
      assert went_back(context) == 2
      assert users(context) == ["look", "second"]
    end

    test "goes back to a mark, also after the Session was closed", context do
      session = open_session(context)
      script(context, [[{"search", %{}}], [mark("here"), {"search", %{}}]])
      :ok = say(context, session, "m1", "look")
      before = messages(context)
      :ok = Shifu.close_session(context.id)

      session = open_session(context)
      script(context, [[{"edit", %{}}], [rewind("did not work", "here")]])
      :ok = say(context, session, "m2", "go on")

      # All up to the results of the answer that made the mark.
      {kept, after_mark} = Enum.split(messages(context), 6)
      assert kept == Enum.take(before, 6)

      assert [%{role: :user, content: "did not work\n\n" <> hint}, %{role: :assistant}] =
               after_mark

      assert hint =~ "left behind: edit."
      assert Map.keys(session(context).assigns.marks) == ["here"]
    end

    test "to a mark that there is none of is an error for the model", context do
      session = open_session(context)
      script(context, [[rewind("back", "nowhere")]])
      :ok = say(context, session, "m1", "look")
      assert told(context, "rewind") == {:error, ~s(there is no mark named "nowhere")}
      assert went_back(context) == 0
    end

    test "waits for the other calls of the answer", context do
      session = open_session(context)
      script(context, [[rewind("back"), {"wait", %{}}]])
      {:ok, ref} = Shifu.push(session, {:user, "look"}, id: "m1")
      assert_receive {:running, worker}
      :ok = Shifu.await_reply(ref, 3_000)
      _state = rest(context)
      assert went_back(context) == 0
      send(worker, :go)
      over(context, session)

      assert went_back(context) == 1
      assert outcomes(context, "wait") == [{:ok, "waited"}]
    end

    test "leaves what came while the model was answering for the next Run", context do
      session = open_session(context)
      script(context, [{:held, [rewind("back")]}])
      {:ok, ref} = Shifu.push(session, {:user, "look"}, id: "m1")
      assert_receive {:answering, model}
      :ok = send_on(session, "m2", "stop that")
      send(model, :go)
      :ok = Shifu.await_reply(ref, 3_000)
      over(context, session)

      assert went_back(context) == 1
      assert users(context) == ["look", "back", "stop that"]
    end

    test "is refused with a call in the background", context do
      session = open_session(context)
      script(context, [[{"later", %{}}], [rewind("back")]])
      :ok = send_and_wait(session, "m1", "look")
      assert_receive {:running, worker}
      await(fn -> outcomes(context, "rewind") != [] end)
      assert outcomes(context, "rewind") == [{:error, :busy}]
      assert went_back(context) == 0
      send(worker, :go)
      over(context, session)
    end

    test "stops what its call has asked for from inside and left", context do
      test = self()

      leaves = fn _args, tool_context ->
        spawn(fn -> Shifu.Tool.call(tool_context, "wait", %{}) end)
        send(test, {:leaving, self()})
        receive(do: (:go -> {:rewind, :last_input, "back"}))
      end

      toolbox = Map.put(context.toolbox, "leaves", run: leaves)
      session = open_session(%{context | toolbox: toolbox})
      script(context, [[{"leaves", %{}}]])
      :ok = send_and_wait(session, "m1", "look")
      assert_receive {:leaving, outer}
      assert_receive {:running, _inner}
      send(outer, :go)
      over(context, session)

      assert went_back(context) == 1
      assert ["look", "back" <> _what_ran] = users(context)
      assert outcomes(context, "wait") == [{:cancelled, nil}]
    end

    test "is refused from inside of another call, which waits for it", context do
      test = self()

      outer = fn _args, tool_context ->
        send(test, {:inner, Shifu.Tool.call(tool_context, "undo", %{})})
        {:ok, "went on"}
      end

      undo = fn _args, _context -> {:rewind, :last_input, "back"} end
      tools = %{"outer" => [run: outer], "undo" => [run: undo]}
      session = open_session(%{context | toolbox: Map.merge(context.toolbox, tools)})
      script(context, [[{"outer", %{}}]])
      :ok = say(context, session, "m1", "look")
      assert_received {:inner, {:ok, {:error, :busy}}}
      assert outcomes(context, "undo") == [{:error, :busy}]
      assert outcomes(context, "outer") == [{:ok, "went on"}]
      assert went_back(context) == 0
    end

    test "of two in one answer goes back once", context do
      session = open_session(context)
      script(context, [[rewind("one"), rewind("two")]])
      :ok = say(context, session, "m1", "look")
      assert [{:error, :busy}, {:ok, _value}] = outcomes(context, "rewind")
      assert users(context) == ["look", "one"]
    end

    test "of two goes back once when the later one ends first", context do
      session = open_session(context)
      calls = for summary <- ["one", "two"], do: {"back", %{"summary" => summary}}
      script(context, [calls])
      :ok = send_and_wait(session, "m1", "look")
      assert_receive {:back, "one", one}
      assert_receive {:back, "two", two}

      send(two, :go)
      await(fn -> match?(%{status: :finished}, rest(context).runtime.calls.open[{"main", 7}]) end)
      send(one, :go)
      over(context, session)

      assert [{:error, :busy}, {:ok, _value}] = outcomes(context, "back")
      assert ["look", "one" <> _hint] = users(context)
    end

    test "from a call in the background is refused", context do
      session = open_session(context)
      script(context, [[{"rewind", %{"summary" => "back"}}]])

      :ok =
        push_and_wait(session, {:call, "rewind", %{"summary" => "back"}},
          id: "c1",
          background: true
        )

      over(context, session)
      await(fn -> outcomes(context, "rewind") != [] end)

      assert {:error, :in_background} in outcomes(context, "rewind")
    end

    test "of a call of the application goes back, too", context do
      session = open_session(context)
      :ok = say(context, session, "m1", "look")
      :ok = push_and_wait(session, {:call, "rewind", %{"summary" => "back"}}, id: "c1")
      over(context, session)

      assert went_back(context) == 1
      assert users(context) == ["look", "back"]
    end

    test "without any input is refused", context do
      session = open_session(context)
      :ok = push_and_wait(session, {:call, "rewind", %{"summary" => "back"}}, id: "c1")
      over(context, session)
      assert outcomes(context, "rewind") == [{:error, :no_input}]
    end

    test "goes nowhere off the path of the line", context do
      session = open_session(context)
      script(context, [[{"search", %{}}], [rewind("back")]])
      :ok = say(context, session, "m1", "look")
      # Where the search ran has been left.
      left = position_of(context, &match?(%{data: %{tool: "search"}}, &1))

      for {to, id} <- [{left, "m2"}, {{"main", 999}, "m3"}] do
        script(context, [[{"jump", %{"to" => to}}]])
        :ok = say(context, session, id, "jump")
        assert told(context, "jump") == {:error, {:no_such_position, to}}
      end

      assert went_back(context) == 1
    end

    test "to an answer creates none of its calls again", context do
      session = open_session(context)
      script(context, [[{"search", %{}}]])
      :ok = say(context, session, "m1", "look")
      # The answer that asks for the search.
      answer = position_of(context, &(&1.type == :call_finished))

      script(context, [[{"jump", %{"to" => answer}}]])
      :ok = say(context, session, "m2", "jump")

      assert ran(context) == ["search"]
      assert told(context, "search") == {:cancelled, nil}
      assert ["look", "jumped" <> _hint] = users(context)
    end

    test "to where the model was asked does not count that as a failure", context do
      session = open_session(context, [Forking, DefaultLoop])
      :ok = say(context, session, "m1", "one")
      request = position_of(context, &(&1.type == :call_requested))

      script(context, [[{"jump", %{"to" => request}}]])
      :ok = say(context, session, "m2", "jump")

      assert ["one", "jumped" <> _hint] = users(context)
      assert {:cancelled, :rewound} in outcomes(context, "model")
      assert [%{role: :assistant} | _earlier] = Enum.reverse(messages(context))
    end

    test "takes back the plugins, also one that was added later", context do
      session = open_session(context)
      script(context, [[mark("here")]])
      :ok = say(context, session, "m1", "look")
      list = session(context).configured
      :ok = Shifu.add_plugin(session, Late)

      script(context, [[rewind("back", "here")]])
      :ok = say(context, session, "m2", "go on")

      assert session(context).configured == list

      assert [_first, _second | _more] =
               Enum.filter(all_entries(context), &(&1.type == :plugins_changed))
    end
  end

  describe "plugins" do
    test "goes back once, also if the Tape failed while its plugins were got ready", context do
      test = self()
      wait? = :atomics.new(1, [])

      init = fn _thread ->
        if :atomics.get(wait?, 1) == 1 do
          send(test, {:init, self()})
          receive(do: (:go -> :ok))
        end

        %{}
      end

      session = open_session(context, [{Late, init: init}, Forking, DefaultLoop])
      script(context, [[{"back", %{"summary" => "again"}}]])
      :ok = send_and_wait(session, "m1", "look")
      assert_receive {:back, "again", tool}
      :ok = Shifu.update_plugin(session, Late, [])
      :atomics.put(wait?, 1, 1)
      line = thread(context)
      send(tool, :go)
      assert_receive {:init, first}

      FaultyTape.break(context.faults, :append, :error)
      note = Entry.custom_recorded("note", nil)
      assert {:error, _reason} = Shifu.append(session, "n1", note)
      await(fn -> Shifu.append(session, "n2", note) == :ok end)
      :atomics.put(wait?, 1, 0)
      send(first, :go)
      await(fn -> went_back(context) == 1 end)
      :ok = over(context, session)
      assert went_back(context) == 1
      assert users(context) == ["look", "again"]
      assert thread(context) == line
    end

    defp keeper(opts), do: [{Gatekeeper, opts}, Forking, DefaultLoop]

    test "can deny the call", context do
      check = fn
        _session, %{type: :call_requested, data: %{tool: "rewind"}} -> {:deny, "no going back"}
        _session, _entry -> :ok
      end

      session = open_session(context, keeper(check_entry: check))
      script(context, [[rewind("back")]])
      :ok = say(context, session, "m1", "look")
      assert told(context, "rewind") == {:denied, "no going back"}
      assert went_back(context) == 0
    end

    test "that refuse the text keep the line where it is", context do
      check = fn
        _session, %{type: :input_received, data: %{input_id: {:rewind, _call}}} ->
          {:deny, "rude"}

        _session, _entry ->
          :ok
      end

      session = open_session(context, keeper(check_entry: check))
      script(context, [[rewind("back")]])
      :ok = say(context, session, "m1", "look")
      assert told(context, "rewind") == {:error, "rude"}
      assert went_back(context) == 0
    end

    test "that deny the result keep the line where it is", context do
      check = fn
        _session, %{type: :call_finished, data: %{value: %{rewound_to: _to}}} -> {:deny, "no"}
        _session, _entry -> :ok
      end

      session = open_session(context, keeper(check_entry: check))
      script(context, [[rewind("back")]])
      :ok = say(context, session, "m1", "look")
      assert told(context, "rewind") == {:result_denied, %{was: :ok, reason: "no"}}
      assert went_back(context) == 0
    end

    test "that break on the text fail the call", context do
      check = fn
        _session, %{type: :input_received, data: %{input_id: {:rewind, _call}}} ->
          raise "broke"

        _session, _entry ->
          :ok
      end

      session = open_session(context, keeper(on_crash: :fail_run, check_entry: check))
      script(context, [[rewind("back")]])
      :ok = send_and_wait(session, "m1", "look")
      await(fn -> retrying?(context) end)
      more_tries(context)
      :ok = over(context, session)
      assert [{:error, %PluginCrash{plugin: Gatekeeper}}] = outcomes(context, "rewind")
      assert went_back(context) == 0
    end

    test "that break on the failure of a refused text fail the call", context do
      test = self()

      check = fn
        _session, %{type: :input_received, data: %{input_id: {:rewind, _call}}} ->
          {:deny, "rude"}

        _session, %{type: :call_finished, data: %{value: "rude"}} ->
          send(test, :broke)
          raise "broke"

        _session, _entry ->
          :ok
      end

      session = open_session(context, keeper(on_crash: :fail_run, check_entry: check))
      script(context, [[rewind("back")]])
      :ok = send_and_wait(session, "m1", "look")
      assert_receive :broke
      await(fn -> retrying?(context) end)
      more_tries(context)
      :ok = over(context, session)
      assert [{:error, %PluginCrash{}}] = outcomes(context, "rewind")
      assert went_back(context) == 0
    end

    test "can add to the text, and that stays beside it", context do
      note = fn
        _session, %{type: :input_received, data: %{input_id: {:rewind, _call}}} = entry ->
          {entry, [Shifu.Plugin.custom("noted", nil)]}

        _session, entry ->
          entry
      end

      session = open_session(context, keeper(prepare_entry: note))
      script(context, [[rewind("back")]])
      :ok = say(context, session, "m1", "look")

      said =
        Enum.find(all_entries(context), &match?(%{data: %{input_id: {:rewind, _call}}}, &1))

      noted = Enum.find(all_entries(context), &(&1.type == :custom_recorded))
      assert noted.number == said.number + 1
      # The outcome and the `:thread_rewound` entry come before them.
      assert noted.data.beside == Entry.position(said)
    end

    # Holds the group in which the text is checked.
    defp held_text(context) do
      test = self()

      check = fn
        _session, %{type: :input_received, data: %{input_id: {:rewind, _call}}} ->
          send(test, {:checking, self()})

          receive do
            :go -> :ok
          end

        _session, _entry ->
          :ok
      end

      session = open_session(context, keeper(check_entry: check))
      script(context, [[rewind("back")]])
      :ok = send_and_wait(session, "m1", "look")
      assert_receive {:checking, pipeline}
      %{session: session, pipeline: pipeline}
    end

    defp let_go do
      receive do
        {:checking, pipeline} -> send(pipeline, :go)
      end
    end

    test "are not overtaken by a stop", context do
      %{session: session} = held_text(context)
      :ok = Shifu.stop(session, "s1", :run)
      over(context, session)
      assert went_back(context) == 0
      assert [{:error, :stopped}] = outcomes(context, "rewind")
    end

    test "aren't asked again after the thread is gone, and it doesn't go back", context do
      %{session: session} = held_text(context)
      crash(context)
      over(context, session)
      assert went_back(context) == 0
      # So the model is asked again.
      assert {_id, :ok, %{text: "ok"}} = context |> outcomes() |> List.last()
      assert Enum.count(outcomes(context), &match?({_id, :unknown, :lost}, &1)) == 1
    end

    test "are asked again after the process of a plugin is gone, and it goes back once",
         context do
      %{session: session} = held_text(context)
      crash_plugin(context, Forking)
      let_go()
      over(context, session)
      assert went_back(context) == 1
      assert users(context) == ["look", "back"]
    end

    test "are asked in vain once the line goes on without a plugin", context do
      %{session: session} = held_text(context)
      last_try(context, Gatekeeper)
      Process.exit(plugin(context, Gatekeeper), :kill)
      over(context, session)
      assert [{:error, :restarted}] = outcomes(context, "rewind")
      assert went_back(context) == 0
    end
  end

  describe "a plugin that comes back" do
    # Marks with `Late` there, then removes it. Its `init` does what `answer` says.
    defp removed(context) do
      test = self()
      answer = start_supervised!({Agent, fn -> fn -> %{} end end}, id: :answer)

      late =
        {Late,
         init: fn _thread ->
           send(test, {:init, self()})
           Agent.get(answer, & &1).()
         end}

      session = open_session(context, [Forking, DefaultLoop, late])
      script(context, [[mark("here")]])
      :ok = say(context, session, "m1", "look")
      assert_received {:init, _pipeline}
      :ok = Shifu.remove_plugin(session, Late)
      script(context, [[rewind("back", "here")]])
      %{session: session, answer: answer}
    end

    test "has to start, or nothing goes back", context do
      %{session: session, answer: answer} = removed(context)
      Agent.update(answer, fn _was -> fn -> raise "no" end end)
      :ok = say(context, session, "m2", "go on")

      assert [{:error, %PluginCrash{plugin: Late}}] = outcomes(context, "rewind")
      assert went_back(context) == 0
    end

    test "takes so long that an input comes, which waits for the next Run", context do
      %{session: session, answer: answer} = removed(context)

      Agent.update(answer, fn _was ->
        fn ->
          receive do
            :go -> %{}
          end
        end
      end)

      :ok = send_and_wait(session, "m2", "go on")
      assert_receive {:init, pipeline}
      :ok = send_on(session, "m3", "stop that")
      send(pipeline, :go)
      over(context, session)

      assert went_back(context) == 1
      assert users(context) == ["look", "back", "stop that"]
    end

    test "is not waited for by what starts meanwhile, which keeps the line", context do
      %{session: session, answer: answer} = removed(context)

      Agent.update(answer, fn _was ->
        fn ->
          receive do
            :go -> %{}
          end
        end
      end)

      :ok = send_and_wait(session, "m2", "go on")
      assert_receive {:init, pipeline}
      :ok = push_and_wait(session, {:call, "wait", %{}}, id: "c1")
      assert_receive {:running, worker}
      send(pipeline, :go)
      await(fn -> outcomes(context, "rewind") != [] end)

      assert outcomes(context, "rewind") == [{:error, :busy}]
      send(worker, :go)
      over(context, session)
      assert went_back(context) == 0
    end
  end

  describe "a crash around the group" do
    test "of the thread after it is written does nothing again", context do
      session = open_session(context)
      script(context, [[{"search", %{}}], [rewind("back")]])
      :ok = say(context, session, "m1", "look")
      crash(context)
      crash(context)
      over(context, session)
      assert went_back(context) == 1
      assert ran(context) == ["search"]
    end

    test "writes all of it as one group", context do
      %{session: session, pipeline: pipeline} = held_text(context)
      test = self()

      FaultyTape.break(context.faults, :append, fn _id, _line, _expected, entries, _opts ->
        send(test, {:group, Enum.map(entries, & &1.type)})
      end)

      send(pipeline, :go)
      assert_receive {:group, group}

      assert group == [
               :call_finished,
               :run_finished,
               :thread_rewound,
               :run_finished,
               :run_started,
               :input_received
             ]

      over(context, session)
    end

    test "when the write gets no answer goes back once", context do
      %{session: session, pipeline: pipeline} = held_text(context)
      FaultyTape.break(context.faults, :append, :lost_answer)
      send(pipeline, :go)
      over(context, session)
      assert went_back(context) == 1
      assert users(context) == ["look", "back"]
    end

    test "when the group can't be written it is tried again", context do
      %{session: session, pipeline: pipeline} = held_text(context)
      FaultyTape.break(context.faults, :append, :error)
      send(pipeline, :go)
      let_go()
      over(context, session)
      assert went_back(context) == 1
    end

    test "when the line can't be looked at the call fails", context do
      session = open_session(context)
      script(context, [[{"wait", %{}}, rewind("back")]])

      :ok = send_and_wait(session, "m1", "look")
      assert_receive {:running, worker}
      _state = rest(context)
      FaultyTape.break(context.faults, :read, :error)
      send(worker, :go)
      over(context, session)
      assert outcomes(context, "rewind") == [{:error, :broken}]
      assert went_back(context) == 0
    end

    test "when the place to go back to can't be read the call fails", context do
      session = open_session(context)
      script(context, [[{"wait", %{}}, rewind("back")]])
      :ok = send_and_wait(session, "m1", "look")
      assert_receive {:running, worker}
      _state = rest(context)
      FaultyTape.break(context.faults, :read, :error)
      send(worker, :go)
      over(context, session)

      assert outcomes(context, "rewind") == [{:error, :broken}]
      assert went_back(context) == 0
    end
  end

  describe "what stays of the conversation" do
    test "is sent to the model byte for byte as before", context do
      events = {:response, 200, [{"content-type", "text/event-stream"}]}

      answer = fn delta, reason ->
        choice = %{"index" => 0, "delta" => delta, "finish_reason" => reason}

        [
          events,
          {:send, ["data: ", JSON.encode!(%{"choices" => [choice]}), "\n\n"]},
          {:send, "data: [DONE]\n\n"}
        ]
      end

      asks = fn name, arguments ->
        function = %{"name" => name, "arguments" => JSON.encode!(arguments)}
        call = %{"index" => 0, "id" => "c_#{name}", "function" => function}
        answer.(%{"tool_calls" => [call]}, "tool_calls")
      end

      service =
        Shifu.FakeService.start([
          asks.("mark", %{name: "here"}),
          asks.("search", %{}),
          asks.("rewind", %{summary: "nothing", to: "here"}),
          answer.(%{"content" => "done"}, "stop")
        ])

      provider =
        {Shifu.Plugins.Model.OpenAI,
         base_url: "http://service.test/v1", api_key: &__MODULE__.key/0, req_options: service}

      session =
        open_session(%{context | toolbox: Map.delete(context.toolbox, "model")}, [
          Forking,
          {Shifu.Plugins.Model, provider: provider},
          {DefaultLoop, model_params: %{model: "large"}}
        ])

      :ok = say(context, session, "m1", "look")

      [_first, second, _third, fourth] =
        for number <- 1..4 do
          assert_receive {:request, ^number, %{body: body}}
          body
        end

      # All the messages of the second request, as text, open the last one.
      [kept, _rest] = String.split(second, ~s(],"model":), parts: 2)
      assert String.starts_with?(fourth, kept <> ",")
      assert JSON.decode!(fourth)["tools"] == JSON.decode!(second)["tools"]
    end
  end

  def key, do: "made-up"
end
