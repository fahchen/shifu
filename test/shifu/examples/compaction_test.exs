defmodule Shifu.Examples.CompactionTest do
  use Shifu.SessionCase, async: true

  import Shifu.ExampleCase, only: [break_everywhere: 2]

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.Approval
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.BackgroundTests
  alias Shifu.Examples.Budget
  alias Shifu.Examples.Compaction
  alias Shifu.Examples.Redactor
  alias Shifu.Fold
  alias Shifu.Session
  alias Shifu.World

  @plugins [
    Approval,
    AutoLint,
    BackgroundTests,
    {Compaction, summarize: &World.summarize/1, max_tokens: 100, keep: 2},
    DefaultLoop
  ]

  @scenarios %{
    "a long Run" => [plan: [["search"], ["search", "search"], ["search"], ["search"]]],
    "a long Run, other inputs and a stop" => [
      plan: [["search"], ["search"], ["search"]],
      inputs: 3,
      stops: 1
    ],
    "summaries that fail, and some that are asked for" => [
      plan: [["search"], ["search"]],
      inputs: 2,
      summary_errors: 4,
      summaries: 2,
      stops: 1
    ],
    "tools that break or move to the background" => [
      plan: [["search", "search"], ["edit_file", "search"], ["search"], ["deploy"]],
      inputs: 2,
      moves: 2,
      crashes: 1,
      unknowns: 1,
      stops: 1
    ],
    "a model that fails, and a plugin that breaks" => [
      plan: [["edit_file"], ["search"], ["search"]],
      model_errors: 2,
      summary_errors: 1,
      faults: 3
    ]
  }

  for {name, scenario} <- @scenarios do
    test "#{name}, broken everywhere" do
      assert break_everywhere(@plugins, unquote(Macro.escape(scenario))) == []
    end
  end

  test "it knows its own summaries and the loop if both have an alias", context do
    summarize = fn _messages -> {:ok, "short"} end
    model = fn _args, _context -> {:ok, %{text: String.duplicate("long ", 200), tools: []}} end
    compaction = {Compaction, as: :mine, summarize: summarize, max_tokens: 200, keep: 1}

    session =
      start(context,
        plugins: [compaction, {DefaultLoop, as: :main}],
        toolbox: %{"model" => [run: model]}
      )

    for id <- 1..3 do
      assert send_and_wait(session, id, "hi") == :ok
      await_idle(context)
    end

    made =
      for %{type: :custom_recorded, data: %{name: "compacted", by: by}} <- entries(context),
          do: by

    assert made == [{Compaction, :mine}]
    assert [%{summary: true, content: "short"} | _rest] = Shifu.status(session).assigns.messages
  end

  # A model that searches three times, then answers. Both models say what they got.
  defp start_with(context, opts \\ [], plugins \\ [], more \\ %{}) do
    test = self()
    count = :counters.new(1, [])

    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      send(test, {:model, texts(messages)})
      :counters.add(count, 1, 1)
      number = :counters.get(count, 1)
      tools = if rem(number, 4) == 0, do: [], else: [%{name: "search", args: %{}}]
      {:ok, Map.merge(%{text: "answer #{number}", tools: tools}, more)}
    end

    opts = Keyword.merge([summarize: summarize(test), max_tokens: 150, keep: 2], opts)
    plugins = Enum.concat(plugins, [{Compaction, opts}, DefaultLoop])
    search = fn _args, _context -> {:ok, "found #{:counters.get(count, 1)}"} end
    toolbox = %{"model" => [run: model], "search" => [run: search]}
    options = [plugins: plugins, toolbox: toolbox, snapshot_every: 3]
    {start(context, options), options}
  end

  defp summarize(test) do
    fn messages ->
      {messages, [%{role: :user, content: prompt}]} = Enum.split(messages, -1)
      send(test, {:summarize, texts(messages)})
      if prompt =~ "Sum up", do: {:ok, "all until " <> List.last(texts(messages))}
    end
  end

  defp texts(messages) do
    for message <- messages do
      case message.content do
        %{text: text} -> text
        {_outcome, value} -> value
        text -> text
      end
    end
  end

  defp say(context, session, text) do
    :ok = send_and_wait(session, text, text)
    await_idle(context)
  end

  defp compact(context, session, id) do
    :ok = Shifu.append(session, id, Compaction.compact())
    await_idle(context)
  end

  defp summaries(context) do
    names = for %{type: :call_requested} = call <- entries(context), into: %{}, do: named(call)

    for %{type: :call_finished, data: data} <- entries(context),
        names[data.call_id] == "compact",
        do: data.outcome
  end

  defp named(call), do: {Entry.position(call), call.data.tool}

  defp asked(who, seen \\ []) do
    receive do
      {^who, texts} -> asked(who, [texts | seen])
    after
      0 -> Enum.reverse(seen)
    end
  end

  defp conversation(session),
    do: session |> Shifu.status() |> get_in([:assigns, :messages]) |> texts()

  test "a long conversation gets shorter before the model is asked", context do
    {session, options} = start_with(context)
    say(context, session, "one")

    assert asked(:model) == [
             ["one"],
             ["one", "answer 1", "found 1"],
             ["all until found 1", "answer 2", "found 2"],
             ["all until found 2", "answer 3", "found 3"]
           ]

    # A summary is summed up as well.
    assert asked(:summarize) == [
             ["one", "answer 1", "found 1"],
             ["all until found 1", "answer 2", "found 2"]
           ]

    # Nobody asks for it again after a restart, with a snapshot or without.
    before = Shifu.status(session).assigns
    :ok = Shifu.close_session(context.id)
    session = start(context, options)
    await(fn -> Shifu.status(session).state == :ready end)
    assert Shifu.status(session).assigns == before
    :ok = Shifu.close_session(context.id)
    session = start(context, Keyword.put(options, :snapshot_every, 1_000))
    await(fn -> Shifu.status(session).state == :ready end)
    assert Shifu.status(session).assigns == before
    assert asked(:summarize) == []
  end

  test "the last messages stay word for word, as many as one likes", context do
    {session, _options} = start_with(context, keep: 4)
    say(context, session, "one")

    assert List.last(asked(:model)) ==
             ["all until found 1", "answer 2", "found 2", "answer 3", "found 3"]

    # Not even the answer that asked for the last result.
    context = %{context | id: context.id <> " 0"}
    on_exit(fn -> Shifu.close_session(context.id) end)
    {session, _options} = start_with(context, keep: 0)
    say(context, session, "one")
    assert List.last(asked(:model)) == ["all until found 2", "answer 3", "found 3"]
  end

  test "as many stay if several are of one entry, such as the end of a stop" do
    opts = [summarize: &World.summarize/1, max_tokens: 10, keep: 5]
    plugins = [{Compaction, opts}, DefaultLoop]
    request = Entry.call_requested("model", %{}, source: DefaultLoop)
    tools = for number <- 1..5, do: %{name: "t#{number}", args: %{}}

    session =
      Fold.apply_entries(Fold.new(plugins), plugins, [
        Entry.run_started(:model, true),
        Entry.input_received(nil, String.duplicate("old ", 100)),
        request,
        Entry.call_finished({"main", 3}, :ok, %{text: "one", tools: []}),
        Entry.run_finished({"main", 1}, :completed),
        Entry.run_started(:model, true),
        Entry.input_received(nil, "use five tools"),
        request,
        Entry.call_finished({"main", 8}, :ok, %{text: "five", tools: tools}),
        # None of them has started, so this is what the model hears of all five.
        Entry.stop_requested(:run, "s1"),
        Entry.run_finished({"main", 6}, :cancelled, :stopped),
        Entry.run_started(:model, true),
        Entry.input_received(nil, "go on"),
        request,
        Entry.call_finished({"main", 14}, :ok, %{text: "fine", tools: []}),
        Entry.run_finished({"main", 12}, :completed),
        Entry.run_started(:model, true),
        Entry.input_received(nil, "next")
      ])

    assert {:ok, [%{data: %{tool: "compact", args: %{upto: upto}}}]} =
             session |> Session.view(Compaction) |> Compaction.propose()

    {_old, stay} = DefaultLoop.split_messages(session, upto)
    results = for _tool <- tools, do: {:tool, {"main", 11}}

    # The five last ones have two of the results, which don't go without the others, nor
    # those without the answer that asked for them.
    assert Enum.map(stay, &{&1.role, &1.position}) ==
             [{:assistant, {"main", 9}}] ++
               results ++
               [{:user, {"main", 13}}, {:assistant, {"main", 15}}, {:user, {"main", 18}}]
  end

  test "what the model counted is better than an estimate", context do
    short = %{usage: %{"total_tokens" => 10}}
    {session, _options} = start_with(context, [max_tokens: 200], [], short)
    say(context, session, "one")
    assert summaries(context) == []

    context = %{context | id: context.id <> " long"}
    on_exit(fn -> Shifu.close_session(context.id) end)
    long = %{usage: %{"total_tokens" => 20_000}}
    {session, _options} = start_with(context, [max_tokens: 10_000], [], long)
    say(context, session, "one")
    # Its messages are short, so a summary would save next to nothing.
    assert summaries(context) == []
    compact(context, session, "c1")
    assert summaries(context) == [:ok]
  end

  test "the application can ask for a summary", context do
    {session, _options} = start_with(context, max_tokens: 100_000)
    say(context, session, "one")
    assert asked(:summarize) == []
    requests = asked(:model)

    compact(context, session, "c1")
    assert conversation(session) == ["all until found 2", "answer 3", "found 3", "answer 4"]
    assert length(requests) == 4
    assert asked(:model) == []

    # There is nothing more to sum up until the conversation goes on.
    :ok = Shifu.append(session, "c2", Compaction.compact())
    _state = rest(context)
    assert Shifu.status(session).run == nil
    assert summaries(context) == [:ok]
  end

  test "the application can write a summary of its own", context do
    {session, _options} = start_with(context, max_tokens: 100_000, keep: 5)
    say(context, session, "one")

    # A Run, its input, the request, the answer, a search and its result.
    :ok = Shifu.append(session, "s1", DefaultLoop.compacted({"main", 7}, "mine"))
    after_it = ["mine", "answer 2", "found 2", "answer 3", "found 3", "answer 4"]
    assert conversation(session) == after_it

    # A summary of it alone would be none.
    :ok = Shifu.append(session, "c1", Compaction.compact())
    _state = rest(context)
    assert summaries(context) == []

    # One up to where the Tape never was changes nothing, and one that goes further than
    # the model has seen takes all of that. Neither keeps the next one away.
    :ok = Shifu.append(session, "s2", DefaultLoop.compacted({"main", 1_000}, "too much"))
    assert conversation(session) == after_it
    %{position: last} = Shifu.status(session)
    :ok = Shifu.append(session, "s3", DefaultLoop.compacted(last, "all mine"))
    assert conversation(session) == ["all mine", "answer 4"]
    say(context, session, "two")
    compact(context, session, "c2")
    assert summaries(context) == [:ok]
  end

  test "one that fails is tried three times, then the model is asked without", context do
    fail = fn _messages -> {:error, :overloaded} end
    {session, _options} = start_with(context, summarize: fail)
    say(context, session, "one")
    assert summaries(context) == [:error, :error, :error]

    assert List.last(asked(:model)) == [
             "one" | for(n <- 1..3, w <- ["answer", "found"], do: "#{w} #{n}")
           ]

    say(context, session, "two")
    assert length(summaries(context)) == 6
  end

  test "one that is stopped leaves the conversation as it was", context do
    test = self()

    wait = fn _messages ->
      send(test, :summarizing)
      Process.sleep(:infinity)
    end

    {session, _options} = start_with(context, summarize: wait)
    :ok = send_and_wait(session, "one", "one")
    assert_receive :summarizing, 2_000
    before = Shifu.status(session).assigns
    [{id, %{tool: "compact"}}] = Enum.to_list(Shifu.status(session).calls)
    :ok = Shifu.stop(session, "s1", id)
    await_idle(context)
    assert summaries(context) == [:cancelled]
    assert List.starts_with?(conversation(session), texts(before.messages))
    # The model is asked all the same, and there is no other summary.
    assert length(asked(:model)) == 4
  end

  describe "it waits" do
    # A conversation of two messages that the model has seen, in a Run that is over.
    # Everything is too long, and nothing has to stay.
    setup do
      plugins = [{Compaction, summarize: &World.summarize/1, max_tokens: 1, keep: 0}, DefaultLoop]

      %{
        plugins: plugins,
        session: plugins |> Fold.new() |> Fold.apply_entries(plugins, exchange(0))
      }
    end

    # An input after that many entries, and the answer to it.
    defp exchange(before, answer \\ %{text: "a", tools: []}) do
      [
        Entry.run_started(:model, true),
        Entry.input_received(nil, "one"),
        request(),
        Entry.call_finished({"main", before + 3}, :ok, answer),
        Entry.run_finished({"main", before + 1}, :completed)
      ]
    end

    # With the Run that is there for it.
    defp input(text), do: [Entry.run_started(:model, true), Entry.input_received(nil, text)]
    defp request, do: Entry.call_requested("model", %{}, source: DefaultLoop)
    defp next(session), do: session |> Session.view(Compaction) |> Compaction.propose()

    test "for the Run of the next input after a stop", %{plugins: plugins, session: session} do
      stopped = [
        Entry.run_started(:model, true),
        Entry.input_received(nil, "two"),
        request(),
        Entry.stop_requested(:run),
        Entry.call_finished({"main", 8}, :cancelled, nil),
        Entry.run_finished({"main", 6}, :cancelled, :stopped)
      ]

      assert next(session) == :pass
      session = Fold.apply_entries(session, plugins, stopped)
      assert List.last(session.assigns.messages).content == "two"
      assert next(session) == :pass
      session = Fold.apply_entries(session, plugins, input("three"))
      assert {:ok, [%{data: %{tool: "compact", args: %{upto: {"main", 3}}}}]} = next(session)
    end

    test "until the tools of an answer are done and the next Run asks the model", %{
      plugins: plugins,
      session: session
    } do
      tools = [%{name: "a", args: %{}}, %{name: "b", args: %{}}]

      # 6 the Run, 7 an input, 8 a request, 9 its answer, 10 and 11 the tools
      {running, over} = 5 |> exchange(%{text: nil, tools: tools}) |> Enum.split(4)

      running =
        Enum.concat(running, [
          Entry.call_requested("a", %{}, source: {{"main", 9}, 1}),
          Entry.call_requested("b", %{}, source: {{"main", 9}, 2}),
          Entry.call_finished({"main", 10}, :ok, 1)
        ])

      session = Fold.apply_entries(session, plugins, running)
      assert next(session) == :pass
      # This Run has asked the model.
      session = Fold.apply_entries(session, plugins, [Entry.call_finished({"main", 11}, :ok, 2)])
      assert next(session) == :pass
      session = Fold.apply_entries(session, plugins, over)
      assert next(session) == :pass
      session = Fold.apply_entries(session, plugins, [Entry.run_started(:model, false)])
      assert {:ok, [%{data: %{tool: "compact"}}]} = next(session)
    end

    # An input of 2,000 bytes, so there is something to sum up, but not too much.
    test "until there are too many tokens, whichever service counts them" do
      opts = [summarize: &World.summarize/1, max_tokens: 2_000, keep: 1]
      plugins = [{Compaction, opts}, DefaultLoop]

      next = fn usage ->
        [run, _input | rest] = exchange(0, %{text: "a", tools: [], usage: usage})
        long = Entry.input_received(nil, String.duplicate("long ", 400))
        entries = Enum.concat([[run, long], rest, input("two")])
        plugins |> Fold.new() |> Fold.apply_entries(plugins, entries) |> next()
      end

      assert next.(nil) == :pass

      # What the documentation of each service says is in there, apart from details.
      for count <- [
            &%{"prompt_tokens" => &1, "completion_tokens" => 50, "total_tokens" => &1 + 50},
            &%{"input_tokens" => &1, "output_tokens" => 50, "total_tokens" => &1 + 50},
            &%{
              "input_tokens" => 10,
              "cache_creation_input_tokens" => 90,
              "cache_read_input_tokens" => &1 - 100,
              "output_tokens" => 50
            },
            &%{
              "input_tokens" => &1,
              "cache_creation_input_tokens" => nil,
              "cache_read_input_tokens" => nil,
              "output_tokens" => 50
            },
            &%{"input_tokens" => &1, "output_tokens" => 50}
          ] do
        assert next.(count.(1_500)) == :pass
        assert {:ok, [%{data: %{tool: "compact"}}]} = next.(count.(1_951))
      end
    end

    test "for the next answer before it trusts what the model counted" do
      opts = [summarize: &World.summarize/1, max_tokens: 1_000, keep: 1]
      plugins = [{Compaction, opts}, DefaultLoop]

      counted = %{text: "a", tools: [], usage: %{"total_tokens" => 9_000}}
      long = Entry.input_received(nil, String.duplicate("long ", 400))

      [run, _input | rest] = exchange(5)
      entries = Enum.concat([exchange(0, counted), [run, long], rest, input("two")])

      session = plugins |> Fold.new() |> Fold.apply_entries(plugins, entries)
      assert {:ok, [%{data: %{tool: "compact"}}]} = next(session)

      # The answer with the count is still there, because this summary leaves it.
      session =
        Fold.apply_entries(session, plugins, [DefaultLoop.compacted({"main", 2}, "short")])

      assert [%{summary: true}, %{content: ^counted} | _later] = session.assigns.messages
      assert next(session) == :pass
    end

    test "for ever if the loop doesn't know summaries", %{session: session} do
      only = [{Compaction, summarize: &World.summarize/1, max_tokens: 1, keep: 0}]
      session = Fold.apply_entries(session, only, input("two"))

      session = %{
        session
        | assigns: %{messages: Enum.concat(session.assigns.messages, [user({"main", 7})])}
      }

      assert {:ok, [%{data: %{args: %{upto: upto}}}]} = next(session)

      session = Fold.apply_entries(session, only, [DefaultLoop.compacted(upto, "short")])
      assert next(session) == :pass
    end

    defp user(position), do: %{role: :user, position: position, content: "two"}
  end

  test "it stands behind a Redactor, and counts for a Budget", context do
    secrets = fn _messages -> {:ok, "the token is sk-1"} end
    redactor = {Redactor, secrets: {__MODULE__, :secrets, []}}
    budget = {Budget, max: 4, tools: ["model", "compact"]}
    {session, _options} = start_with(context, [summarize: secrets], [redactor, budget])
    :ok = send_and_wait(session, "one", "one")
    await(fn -> Shifu.status(session).held != [] end)

    assert [%{reason: :over_budget, entry: %{data: %{tool: "compact"}}}] =
             Shifu.status(session).held

    assert ["the token is ***" | _later] = conversation(session)
    refute inspect(entries(context)) =~ "sk-1"

    :ok = Shifu.append(session, "more", Entry.custom_recorded("budget_reset", nil))
    await_idle(context)
  end

  @doc false
  def secrets, do: ["sk-1"]
end
