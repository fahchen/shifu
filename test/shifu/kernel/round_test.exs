defmodule Shifu.Kernel.RoundTest do
  use ExUnit.Case, async: true

  import Shifu.Plugin, only: [assign: 3, call: 1, call: 2, call: 3, custom: 2, defer: 1]

  alias Shifu.Entry
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Gate
  alias Shifu.Kernel.Round
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.PluginCrash
  alias Shifu.Toolbox

  defmodule First do
    use Shifu.Scripted
  end

  defmodule Second do
    use Shifu.Scripted
  end

  # Only proposes and keeps state.
  defmodule Watcher do
    use Shifu.Scripted, only: [:propose, :apply_entry]
  end

  @run [run: &__MODULE__.run/2]
  @tools %{
    "lint" => @run,
    "deploy" => @run,
    "model" => [drop_on_stop: true] ++ @run,
    "strict" => [schema: %{type: "object", additionalProperties: false}] ++ @run,
    "edit" =>
      [schema: %{type: "object", required: ["path"], properties: %{path: %{type: "string"}}}] ++
        @run
  }

  def run(args, _context), do: {:ok, args}

  @at ~U[2026-12-23 12:30:00Z]
  @input Entry.input_received("m1", "hi")

  defp state(plugins, entries \\ []) do
    plugins = Enum.concat(plugins, [{Toolbox, tools: @tools}])
    {:ok, setup} = Setup.new(id: "s_1", plugins: plugins, tools: %{})
    force(setup.state, entries).state
  end

  # Writes what nobody can prevent, and has the plugins apply it.
  defp force(state, entries) do
    Enum.reduce(entries, Draft.new(state, @at), fn entry, draft ->
      draft.state
      |> State.with_consequences(entry)
      |> Enum.reduce(draft, fn entry, draft ->
        {:ok, draft} = Draft.put(draft, entry)
        draft
      end)
    end)
  end

  # The type and the data worth looking at, for each entry of a draft.
  defp written(draft) do
    for entry <- Draft.entries(draft), do: {entry.position, entry.type, entry.data}
  end

  defp crashes(draft), do: for({:plugin_crashed, crash} <- draft.notices, do: crash)

  defp prepare(fun), do: [prepare_entry: fun]
  defp check(fun), do: [check_entry: fun]
  defp answer(answer), do: check(fn _session, _entry -> answer end)
  defp step(fun), do: [propose: fun]
  defp propose(entries), do: step(fn _session -> {:ok, entries} end)

  # Once: as long as the Tape is empty.
  defp propose_first(entries),
    do: step(fn session -> if session.position == 0, do: {:ok, entries}, else: :pass end)

  describe "an entry from outside" do
    test "is written at the next position, and applied" do
      assert {:ok, draft} = Round.take(state([First]), @input, @at)

      assert [%Entry{position: 1, at: @at, mark: nil, type: :input_received}] =
               Draft.entries(draft)

      assert draft.state.session.run.started_at == 1
      assert draft.notices == []
    end

    test "is refused if the rules don't allow it, without asking a plugin" do
      plugins = [{First, prepare(fn _session, _entry -> raise "not asked" end)}]
      state = state(plugins, [@input])

      assert {{:error, {:duplicate, 1}}, draft} = Round.take(state, @input, @at)
      assert draft.entries == []
      assert draft.notices == []

      late = Entry.call_finished(7, :ok, nil)
      assert {{:error, :not_open}, _draft} = Round.take(state, late, @at)
    end

    test "says that it comes from the application, whatever it claimed" do
      claimed = custom("approved", nil)
      claimed = %{claimed | data: %{claimed.data | by: First, beside: 3, entry_id: "a1"}}

      assert {:ok, draft} = Round.take(state([]), claimed, @at)

      assert [{1, :custom, %{by: :app, beside: nil, entry_id: "a1"}}] = written(draft)
    end
  end

  describe "preparing an entry" do
    test "gives each plugin what the one before made of it" do
      add = fn text ->
        prepare(fn _session, entry -> update_in(entry.data.content, &(&1 <> text)) end)
      end

      assert {:ok, draft} =
               Round.take(state([{First, add.("1")}, {Second, add.("2")}]), @input, @at)

      assert [{1, :input_received, %{content: "hi12"}}] = written(draft)
    end

    test "shows the entry without a position, and ignores one that is made up" do
      test = self()

      forge = fn _session, entry ->
        send(test, {:asked, entry.position, entry.at})
        %{entry | position: 9, at: :mine}
      end

      forged = %{@input | position: 9, at: @at}
      assert {:ok, draft} = Round.take(state([{First, prepare(forge)}]), forged, @at)
      assert_received {:asked, nil, nil}
      assert [%Entry{position: 1, at: @at, mark: nil}] = Draft.entries(draft)
    end

    test "can add custom entries around it, which say who added them to what" do
      around = fn _session, entry -> [custom("a", 1), entry, custom("b", 2)] end
      after_it = fn _session, entry -> [entry, custom("c", 3)] end
      plugins = [{First, prepare(around)}, {Second, prepare(after_it)}]

      assert {:ok, draft} = Round.take(state(plugins, [@input]), custom("x", nil), @at)

      assert [
               {2, :custom, %{name: "a", by: First, beside: 3}},
               {3, :custom, %{name: "x", by: :app, beside: nil}},
               {4, :custom, %{name: "c", by: Second, beside: 3}},
               {5, :custom, %{name: "b", by: First, beside: 3}}
             ] = written(draft)
    end

    test "wrongly counts as a crash" do
      mistakes = [
        fn _entry -> :ok end,
        fn entry -> {:ok, entry} end,
        fn _entry -> [] end,
        fn _entry -> [custom("a", nil)] end,
        fn entry -> %Entry{type: entry.type, data: entry.data} end,
        fn entry -> put_in(entry.data.input_id, "m2") end,
        fn entry -> %{entry | data: %{input_id: "m1"}} end,
        fn entry -> [entry, entry] end,
        fn entry -> [entry, call("lint")] end,
        fn entry -> [entry, %Entry{type: :custom}] end
      ]

      for answer <- mistakes do
        plugins = [{First, prepare(fn _session, entry -> answer.(entry) end)}]

        assert {{:crash, crash}, draft} = Round.take(state(plugins), @input, @at)

        assert %PluginCrash{
                 plugin: First,
                 callback: :prepare_entry,
                 reason: {:invalid_answer, _value}
               } = crash

        assert crashes(draft) == [crash]
        assert draft.entries == []
      end
    end
  end

  describe "checking an entry" do
    test "shows every plugin what would be written, wherever it stands" do
      test = self()

      look = fn who ->
        check(fn _session, entry ->
          send(test, {who, entry.type, entry.position, entry.data})
          :ok
        end)
      end

      change = fn _session, entry -> [put_in(entry.data.content, "new"), custom("a", 1)] end
      plugins = [{First, look.(1)}, {Second, prepare(change) ++ look.(2)}]
      assert {:ok, _draft} = Round.take(state(plugins), @input, @at)

      for who <- [1, 2] do
        assert_received {^who, :input_received, nil, %{content: "new"}}
        assert_received {^who, :custom, nil, %{name: "a", by: Second}}
      end
    end

    test "sends a denied input or custom entry back" do
      for entry <- [@input, custom("note", 1)] do
        plugins = [{First, answer({:deny, :closed})}]
        assert {{:rejected, :closed}, draft} = Round.take(state(plugins), entry, @at)
        assert draft.entries == []
        assert draft.state.session.position == 0
      end
    end

    test "takes the strictest answer, whoever gives it" do
      for {first, second, value} <- [
            {{:hold, 1}, {:deny, 2}, 2},
            {{:deny, 1}, {:hold, 2}, 1},
            {{:deny, 1}, {:deny, 2}, 1}
          ] do
        plugins = [
          {First, answer(first)},
          {Second, answer(second)},
          {Watcher, propose([call("lint")])}
        ]

        assert {:write, draft} = Round.next(state(plugins), @at)

        assert [_request, {2, :call_finished, %{outcome: :denied, value: ^value}}] =
                 written(draft)
      end

      plugins = [
        {First, answer({:hold, 1})},
        {Second, answer({:hold, 2})},
        {Watcher, propose([call("lint")])}
      ]

      assert {:idle, %{held: [%{reason: 1}]}, _draft} = Round.next(state(plugins), @at)
    end

    test "wrongly counts as a crash" do
      for answer <- [{:ok, @input}, true, {:hold, :later}] do
        assert {{:crash, crash}, draft} =
                 Round.take(state([{First, answer(answer)}]), @input, @at)

        assert crash.callback == :check_entry
        assert crash.reason == {:invalid_answer, answer}
        assert draft.entries == []
      end
    end

    test "holds a call if a plugin crashes, even if another one denies it" do
      plugins = [
        {First, answer({:deny, :no})},
        {Second, check(fn _session, _entry -> raise "oops" end)},
        {Watcher, propose([call("lint")])}
      ]

      assert {:idle, %{held: [%{reason: {:plugin_crashed, crash}}]}, draft} =
               Round.next(state(plugins), @at)

      assert crash.reason == %RuntimeError{message: "oops"}
      assert crashes(draft) == [crash]
    end

    test "counts for the entries around it, too" do
      note = prepare(fn _session, entry -> [entry, custom("a", nil)] end)

      no_notes = fn _session, entry ->
        if entry.type == :custom, do: {:deny, :no_notes}, else: :ok
      end

      plugins = [{First, note}, {Second, check(no_notes)}]
      assert {{:rejected, :no_notes}, _draft} = Round.take(state(plugins), @input, @at)

      # What was denied may be in them, so they are not written either.
      plugins = [{First, note}, {Second, check(no_notes) ++ propose([call("lint")])}]
      assert {:write, draft} = Round.next(state(plugins), @at)

      assert [{1, :call_requested, _data}, {2, :call_finished, %{value: :no_notes}}] =
               written(draft)
    end
  end

  describe "the arguments of a call" do
    defp edit(args, script) do
      Round.next(state([{First, script ++ propose([call("edit", args)])}]), @at)
    end

    test "have to fit the schema of the tool" do
      test = self()

      ask =
        check(fn _session, entry ->
          send(test, {:asked, entry})
          :ok
        end)

      assert {:write, draft} = edit(%{"path" => "a"}, ask)
      assert [{1, :call_requested, _data}] = written(draft)
      assert_received {:asked, _entry}

      assert {:write, draft} = edit(%{"path" => 1}, ask)

      assert [_request, {2, :call_finished, %{outcome: :denied, value: value}}] = written(draft)
      assert value == {:invalid_args, ["#/path: value is not of type string"]}
      refute_received {:asked, _entry}
    end

    test "are JSON" do
      for {tool, args} <- [
            {"edit", %{path: "a"}},
            {"edit", {:path, "a"}},
            {"strict", %{path: "a"}}
          ] do
        assert {:write, draft} = Round.next(state([{First, propose([call(tool, args)])}]), @at)
        assert [_request, {2, :call_finished, %{outcome: :denied}}] = written(draft)
      end
    end

    test "can be anything without a schema" do
      assert {:write, draft} =
               Round.next(state([{First, propose([call("model", {:path, "a"})])}]), @at)

      assert [{1, :call_requested, %{args: {:path, "a"}}}] = written(draft)
    end

    test "are checked as they are after every plugin prepared them" do
      fix = prepare(fn _session, entry -> put_in(entry.data.args, %{"path" => "a"}) end)
      break = prepare(fn _session, entry -> put_in(entry.data.args, %{}) end)
      assert {:write, draft} = edit(%{}, fix)
      assert [{1, :call_requested, %{args: %{"path" => "a"}}}] = written(draft)

      assert {:write, draft} = edit(%{"path" => "a"}, break)
      assert [_request, {2, :call_finished, %{value: {:invalid_args, _errors}}}] = written(draft)
    end
  end

  describe "a result" do
    @open [@input, Entry.call_requested("lint", %{})]

    test "that is denied isn't written, only how the call ended" do
      deny = answer({:deny, :too_long})
      result = Entry.call_finished(2, :ok, "x")

      assert {:ok, draft} = Round.take(state([{First, deny}], @open), result, @at)

      assert written(draft) == [
               {3, :call_finished,
                %{call_id: 2, outcome: :result_denied, value: %{was: :ok, reason: :too_long}}}
             ]
    end

    test "that is none can't be denied" do
      deny = answer({:deny, :no})

      for outcome <- [:cancelled, :unknown] do
        result = Entry.call_finished(2, outcome, nil)
        assert {:ok, draft} = Round.take(state([{First, deny}], @open), result, @at)
        assert [{3, :call_finished, %{outcome: ^outcome, value: nil}}] = written(draft)
      end
    end

    test "is not written as long as a plugin breaks on it" do
      break = [
        apply_entry: fn session, entry ->
          if entry.type == :call_finished, do: raise("oops"), else: session
        end
      ]

      state = state([{First, break}], @open)

      assert {{:crash, crash}, draft} = Round.take(state, Entry.call_finished(2, :ok, 1), @at)
      assert %PluginCrash{plugin: First, callback: :apply_entry} = crash
      assert draft.state == state
      assert crashes(draft) == [crash]
    end
  end

  test "a move to the background that is denied leaves the call where it is" do
    deny = answer({:deny, :model})

    assert {{:rejected, :model}, draft} =
             Round.take(state([{First, deny}], @open), Entry.call_deferred(2, nil), @at)

    assert draft.state.session.calls[2].mode == :foreground
  end

  describe "what to do next" do
    test "is nothing if every plugin passes" do
      assert {:idle, idle, draft} = Round.next(state([First, Second]), @at)
      assert idle == %{held: [], wait: nil, after: nil}
      assert draft.entries == []
    end

    test "is up to the first plugin that doesn't pass" do
      plugins = [
        First,
        {Second, step(fn _session -> {:wait, :model} end)},
        {Watcher, propose([call("lint")])}
      ]

      assert {:idle, %{wait: :model, after: nil}, _draft} = Round.next(state(plugins), @at)

      plugins = [{First, step(fn _session -> {:wait, :backoff, after: 50} end)}]
      assert {:idle, %{wait: :backoff, after: 50}, _draft} = Round.next(state(plugins), @at)
    end

    test "may be a group, in which each entry sees the ones before" do
      gate =
        check(fn session, entry ->
          if entry.data.tool == "deploy" and Shifu.Plugin.running?(session, "lint"),
            do: {:hold, :linting},
            else: :ok
        end)

      plugins = [
        {First, gate},
        {Second, propose([call("lint", %{}, wake: false), call("deploy")])}
      ]

      assert {:write, draft} = Round.next(state(plugins), @at)

      assert written(draft) == [
               {1, :call_requested,
                %{tool: "lint", args: %{}, source: Second, meta: %{wake: false}}}
             ]

      assert Map.keys(draft.requests) == [1]
      assert draft.requests[1].position == 1
    end

    test "keeps the source a loop gives to a call" do
      plugins = [{First, propose([call("lint", %{}, source: {3, 1})])}]

      assert {:write, draft} = Round.next(state(plugins), @at)
      assert [{1, :call_requested, %{source: {3, 1}}}] = written(draft)
    end

    test "is the next plugin's turn if a proposal is denied as a whole" do
      protect = fn _session, entry ->
        if entry.type == :stop_requested, do: {:deny, :protected}, else: :ok
      end

      plugins = [
        {First, propose([custom("note", nil), Entry.stop_requested(2)])},
        {Second, check(protect) ++ propose([call("lint")])}
      ]

      assert {:write, draft} = Round.next(state(plugins, @open), @at)
      assert [{3, :call_requested, %{source: Second}}] = written(draft)
    end

    test "can be a stop, a move, an input or a note, without IDs of their own" do
      forged = %{custom("note", nil) | version: 3}
      forged = %{forged | data: %{forged.data | by: :app, entry_id: "a1", beside: 1}}

      entries = [
        Entry.input_received("m9", "queued"),
        forged,
        defer(2),
        Entry.stop_requested(2, "s9")
      ]

      assert {:write, draft} = Round.next(state([{First, propose(entries)}], @open), @at)

      assert [
               {3, :input_received, %{input_id: nil}},
               {4, :custom, %{by: First, entry_id: nil, beside: nil}},
               {5, :call_deferred, %{call_id: 2}},
               {6, :stop_requested, %{stop_id: nil, target: 2}}
             ] = written(draft)
    end

    test "a call nobody brings a tool for never starts" do
      assert {:write, draft} = Round.next(state([{First, propose([call("search")])}]), @at)

      assert [
               _request,
               {2, :call_finished, %{call_id: 1, outcome: :denied, value: :not_registered}}
             ] = written(draft)

      assert draft.requests == %{}
    end

    test "is nothing after a proposal that isn't allowed" do
      mistakes = [
        :busy,
        :malformed,
        :stops_the_run,
        :not_a_plugins_result
      ]

      proposals = [
        Entry.run_finished(:done),
        :lint,
        Entry.stop_requested(:run),
        Entry.call_finished(2, :ok, 1)
      ]

      for {reason, entry} <- Enum.zip(mistakes, proposals) do
        plugins = [
          {First, propose([custom("note", nil), entry])},
          {Second, propose([call("lint")])}
        ]

        assert {:idle, _idle, draft} = Round.next(state(plugins, @open), @at)

        assert [
                 %PluginCrash{
                   plugin: First,
                   callback: :propose,
                   reason: {:invalid_proposal, ^reason, _value}
                 }
               ] = crashes(draft)

        assert draft.entries == []
      end
    end

    test "is nothing after a plugin broke" do
      for answer <- [fn _session -> raise "oops" end, fn _session -> {:ok, []} end] do
        plugins = [{First, step(answer)}, {Second, propose([call("lint")])}]

        assert {:idle, _idle, draft} = Round.next(state(plugins), @at)
        assert [%PluginCrash{plugin: First, callback: :propose}] = crashes(draft)
        assert draft.state.skipped == %{}
      end
    end

    test "is nothing if another plugin breaks on the proposal" do
      break = [apply_entry: fn _session, _entry -> :oops end]
      plugins = [{First, propose([call("lint")])}, {Second, break}]

      assert {:idle, _idle, draft} = Round.next(state(plugins), @at)
      assert [%PluginCrash{plugin: Second, reason: {:not_a_session, :oops}}] = crashes(draft)
    end
  end

  describe "a call that gives up its result to a stop" do
    @calls [
      @input,
      Entry.call_requested("deploy", %{}, source: First),
      Entry.call_requested("model", %{}, source: First)
    ]

    test "ends together with the stop of the Run, and others don't" do
      draft = force(state([First], @calls), [Entry.stop_requested(:run, "s1")])

      assert [
               {4, :stop_requested, %{target: :run}},
               {5, :call_finished, %{call_id: 3, outcome: :cancelled, value: nil}}
             ] = written(draft)

      answer = Entry.call_finished(3, :ok, "an answer")
      assert {{:error, :not_open}, _draft} = Round.take(draft.state, answer, @at)
      assert {:ok, _draft} = Round.take(draft.state, Entry.call_finished(2, :ok, "live"), @at)
    end

    test "ends together with a stop of its own, whoever asks for it" do
      for {target, ended} <- [{2, []}, {3, [3]}] do
        stop = Entry.stop_requested(target)
        state = state([{First, propose([stop])}], @calls)
        assert {:write, proposed} = Round.next(state, @at)

        for draft <- [proposed, force(state, [stop])],
            do:
              assert(for({_p, :call_finished, data} <- written(draft), do: data.call_id) == ended)
      end
    end

    test "goes on in the background when the Run is stopped" do
      moved = Enum.concat(@calls, [Entry.call_deferred(3, nil)])
      draft = force(state([First], moved), [Entry.stop_requested(:run, "s1")])
      assert [{5, :stop_requested, _data}] = written(draft)
    end
  end

  describe "a plugin that may be skipped" do
    defp skippable(script), do: {Watcher, [on_crash: :skip] ++ script}

    test "is left out once it breaks on an entry" do
      break = [apply_entry: fn _session, _entry -> raise "oops" end] ++ propose([call("deploy")])
      plugins = [skippable(break), {Second, propose_first([call("lint")])}]

      assert {:ok, draft} = Round.take(state(plugins), @input, @at)
      assert [{1, :input_received, _data}] = written(draft)
      assert [%PluginCrash{plugin: Watcher}] = crashes(draft)

      assert {:idle, _idle, _draft} = Round.next(draft.state, @at)
      assert {:ok, draft} = Round.take(draft.state, custom("x", nil), @at)
      assert draft.notices == []
    end

    test "is left out once it breaks on what to do next" do
      for answer <- [fn _session -> raise "oops" end, fn _session -> {:ok, [:lint]} end] do
        plugins = [skippable(step(answer)), {Second, propose([call("lint")])}]

        assert {:write, draft} = Round.next(state(plugins), @at)
        assert [{1, :call_requested, %{source: Second}}] = written(draft)
        assert Map.keys(draft.state.skipped) == [Watcher]
      end
    end

    test "leaves its assigns as they are" do
      write = fn session, entry ->
        if entry.position == 2, do: raise("oops"), else: assign(session, :lint, :ok)
      end

      state = state([skippable(apply_entry: write)], [@input])
      assert {:ok, draft} = Round.take(state, custom("x", nil), @at)
      assert draft.state.session.assigns == %{lint: :ok}
    end

    test "can't prevent anything any more once it broke on that" do
      checks = check(fn _session, _entry -> raise "oops" end)
      plugins = [{First, [on_crash: :skip] ++ checks ++ propose_first([call("deploy")])}]
      assert {:write, draft} = Round.next(state(plugins), @at)
      assert [{1, :call_requested, %{tool: "deploy"}}] = written(draft)
      assert [%PluginCrash{plugin: First}] = crashes(draft)
    end

    test "is not asked about a custom entry after it broke on the original" do
      break = [apply_entry: fn _session, _entry -> raise "oops" end]
      note = prepare(fn _session, entry -> [entry, custom("a", nil)] end)

      assert {:ok, draft} = Round.take(state([{First, note}, skippable(break)]), @input, @at)
      assert [{1, :input_received, _input}, {2, :custom, _note}] = written(draft)
      assert [%PluginCrash{plugin: Watcher}] = crashes(draft)
    end
  end

  describe "running a call again" do
    @retried Entry.put_position(Entry.call_requested("deploy", %{to: "prod"}), 2, @at)

    defp ask(plugins), do: plugins |> state(@open) |> Draft.new(@at) |> Gate.ask_retry(@retried)

    test "asks the plugins, who know the call by its position" do
      test = self()

      look = fn _session, entry ->
        send(test, {:asked, entry.position})
        :ok
      end

      never = prepare(fn _session, _entry -> raise "too late to change it" end)
      assert {:ok, draft} = ask([{First, check(look) ++ never}])
      assert_received {:asked, 2}
      assert draft.entries == []

      hold = answer({:hold, :paused})
      deny = answer({:deny, :no})
      assert ask([{First, hold}]) == {:hold, :paused}
      assert ask([{First, hold}, {Second, deny}]) == {:deny, :no}
    end

    test "needs every plugin to be working" do
      broken = check(fn _session, _entry -> raise "oops" end)
      assert {:crash, crash, draft} = ask([{First, broken}])
      assert crashes(draft) == [crash]
    end
  end
end
