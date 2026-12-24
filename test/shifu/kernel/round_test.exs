defmodule Shifu.Kernel.RoundTest do
  use ExUnit.Case, async: true

  import Shifu.Plugin, only: [assign: 3, call: 1, call: 2, call: 3, custom: 2, defer: 1]

  alias Shifu.Entry
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Gate
  alias Shifu.Kernel.Round
  alias Shifu.Kernel.State
  alias Shifu.PluginCrash

  defmodule First do
    use Shifu.Scripted
  end

  defmodule Second do
    use Shifu.Scripted
  end

  # Has no before_append of its own, so it may be skipped.
  defmodule Watcher do
    use Shifu.Scripted, only: [:next_step, :apply_entry]
  end

  defmodule Tool do
    @behaviour Shifu.Executor

    @impl Shifu.Executor
    def run(args, _context), do: {:ok, args}
  end

  defmodule Model do
    @behaviour Shifu.Executor

    @impl Shifu.Executor
    def run(_args, _context), do: {:ok, "an answer"}

    @impl Shifu.Executor
    def drop_on_stop?, do: true
  end

  @at ~U[2026-12-23 12:30:00Z]
  @input Entry.input_received("m1", "hi")

  defp state(plugins, entries \\ []) do
    {:ok, config} = Config.new(plugins, %{"lint" => Tool, "deploy" => Tool, "model" => Model})
    {:ok, state} = State.new(config, "s_1")
    Round.force(state, entries, @at).state
  end

  # The type and the data worth looking at, for each entry of a draft.
  defp written(draft) do
    for entry <- Draft.entries(draft), do: {entry.position, entry.type, entry.data}
  end

  defp crashes(draft), do: for({:plugin_crashed, crash} <- draft.notices, do: crash)

  defp before(fun), do: [before_append: fun]
  defp step(fun), do: [next_step: fun]
  defp propose(entries), do: step(fn _session -> {:propose, entries} end)

  # Once: as long as the Tape is empty.
  defp propose_first(entries),
    do: step(fn session -> if session.position == 0, do: {:propose, entries}, else: :pass end)

  describe "an entry from outside" do
    test "is written at the next position, and applied" do
      assert {:ok, draft} = Round.take(state([First]), @input, @at)

      assert [%Entry{position: 1, at: @at, mark: nil, type: :input_received}] =
               Draft.entries(draft)

      assert draft.state.session.run.started_at == 1
      assert draft.notices == []
    end

    test "is refused if the rules don't allow it, without asking a plugin" do
      plugins = [{First, before(fn _session, _entry -> raise "not asked" end)}]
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

  describe "before an entry is written" do
    test "each plugin gets what the one before made of it" do
      add = fn text ->
        before(fn _session, entry -> {:ok, update_in(entry.data.content, &(&1 <> text))} end)
      end

      assert {:ok, draft} =
               Round.take(state([{First, add.("1")}, {Second, add.("2")}]), @input, @at)

      assert [{1, :input_received, %{content: "hi12"}}] = written(draft)
    end

    test "a plugin sees the entry without a position" do
      test = self()

      look = fn _session, entry ->
        send(test, {:asked, entry.position, entry.at})
        {:ok, entry}
      end

      forged = %{@input | position: 9, at: @at}
      assert {:ok, draft} = Round.take(state([{First, before(look)}]), forged, @at)
      assert_received {:asked, nil, nil}
      assert [%Entry{position: 1}] = Draft.entries(draft)
    end

    test "a position a plugin makes up is replaced" do
      forge = before(fn _session, entry -> {:ok, %{entry | position: 9, at: :mine}} end)

      assert {:ok, draft} = Round.take(state([{First, forge}]), @input, @at)
      assert [%Entry{position: 1, at: @at}] = Draft.entries(draft)
    end

    test "a denied input or custom entry goes back to the sender" do
      deny = before(fn _session, _entry -> {:deny, :closed} end)

      for entry <- [@input, custom("note", 1)] do
        assert {{:rejected, :closed}, draft} = Round.take(state([{First, deny}]), entry, @at)
        assert draft.entries == []
        assert draft.state.session.position == 0
      end
    end

    test "later plugins are asked even after one said no, and the strictest wins" do
      test = self()

      answer = fn answer ->
        before(fn _session, _entry ->
          send(test, answer)
          answer
        end)
      end

      for {first, second, value} <- [
            {{:hold, 1}, {:deny, 2}, {:denied, 2}},
            {{:deny, 1}, {:hold, 2}, {:denied, 1}},
            {{:deny, 1}, {:deny, 2}, {:denied, 1}}
          ] do
        plugins = [
          {First, answer.(first)},
          {Second, answer.(second)},
          {Watcher, propose([call("lint")])}
        ]

        assert {:write, draft} = Round.next(state(plugins), @at)
        assert_received ^first
        assert_received ^second
        assert [_request, {2, :call_finished, %{value: ^value}}] = written(draft)
      end

      plugins = [
        {First, answer.({:hold, 1})},
        {Second, answer.({:hold, 2})},
        {Watcher, propose([call("lint")])}
      ]

      assert {:idle, %{held: [%{reason: 1}]}, _draft} = Round.next(state(plugins), @at)
    end
  end

  describe "a mistake in before_append" do
    # What the plugin answers, and what is wrong with it.
    test "counts as a crash" do
      mistakes = [
        invalid_answer: fn _entry -> :ok end,
        original_not_first: fn _entry -> {:ok, []} end,
        original_not_first: fn entry -> {:ok, [custom("before", nil), entry]} end,
        original_not_first: fn entry -> {:ok, %Entry{type: entry.type, data: entry.data}} end,
        changed_identity: fn entry -> {:ok, put_in(entry.data.input_id, "m2")} end,
        changed_identity: fn entry -> {:ok, %{entry | data: %{input_id: "m1"}}} end,
        invalid_extras: fn entry -> {:ok, [entry, entry]} end,
        invalid_extras: fn entry -> {:ok, [entry, call("lint")]} end,
        invalid_extras: fn entry -> {:ok, [entry, %Entry{type: :custom}]} end,
        hold_not_allowed: fn _entry -> {:hold, :later} end
      ]

      for {reason, answer} <- mistakes do
        plugins = [{First, before(fn _session, entry -> answer.(entry) end)}]

        assert {{:crash, crash}, draft} = Round.take(state(plugins), @input, @at)

        assert %PluginCrash{plugin: First, callback: :before_append, reason: {^reason, _value}} =
                 crash

        assert crashes(draft) == [crash]
        assert draft.entries == []
      end
    end

    test "wins over a denial, because the entry may not be fit to be written" do
      plugins = [
        {First, before(fn _session, _entry -> {:deny, :no} end)},
        {Second, before(fn _session, _entry -> raise "no redaction today" end)},
        {Watcher, propose([call("lint", %{key: "secret"})])}
      ]

      assert {:idle, %{held: [%{reason: {:plugin_crashed, crash}}]}, draft} =
               Round.next(state(plugins), @at)

      assert crash.reason == %RuntimeError{message: "no redaction today"}
      assert crashes(draft) == [crash]
    end
  end

  describe "extras" do
    defp note(name), do: before(fn _session, entry -> {:ok, [entry, custom(name, nil)]} end)

    defp quiet_for_custom(fun) do
      before(fn
        _session, %{type: :custom} = entry -> {:ok, entry}
        session, entry -> fun.(session, entry)
      end)
    end

    test "are written after the original, and say who added them to what" do
      two = before(fn _session, entry -> {:ok, [entry, custom("a", 1), custom("b", 2)]} end)

      assert {:ok, draft} = Round.take(state([{First, two}], [@input]), custom("x", nil), @at)

      assert [
               {2, :custom, %{name: "x", by: :app}},
               {3, :custom, %{name: "a", by: First, beside: 2}},
               {4, :custom, %{name: "b", by: First, beside: 2}}
             ] = written(draft)
    end

    test "are checked by later plugins only, which may change or refuse them" do
      change = fn
        _session, %{type: :custom} = entry -> {:ok, put_in(entry.data.data, :changed)}
        _session, entry -> {:ok, entry}
      end

      assert {:ok, draft} =
               Round.take(state([{First, note("a")}, {Second, before(change)}]), @input, @at)

      assert [_input, {2, :custom, %{data: :changed}}] = written(draft)

      refuse = fn
        _session, %{type: :custom} -> {:deny, :no_notes}
        _session, entry -> {:ok, entry}
      end

      assert {:ok, draft} =
               Round.take(state([{First, note("a")}, {Second, before(refuse)}]), @input, @at)

      assert [{1, :input_received, _data}] = written(draft)

      assert {:ok, draft} =
               Round.take(state([{First, before(refuse)}, {Second, note("a")}]), @input, @at)

      assert [_input, {2, :custom, _data}] = written(draft)
    end

    test "can't have extras of their own" do
      assert {{:crash, crash}, draft} =
               Round.take(state([{First, note("a")}, {Second, note("b")}]), @input, @at)

      assert %PluginCrash{plugin: Second, reason: {:extra_of_extra, _entry}} = crash
      assert draft.entries == []
    end

    test "take the original with them if a plugin breaks on them" do
      plugins = [
        {First, note("a")},
        {Second,
         before(fn _session, entry ->
           if entry.type == :custom, do: raise("oops"), else: {:ok, entry}
         end)}
      ]

      assert {{:crash, %PluginCrash{plugin: Second}}, draft} =
               Round.take(state(plugins), @input, @at)

      assert draft.state.session.position == 0
    end

    test "stay with a denied call, and not with a held one" do
      note = quiet_for_custom(fn _session, entry -> {:ok, [entry, custom("a", nil)]} end)
      answer = fn answer -> quiet_for_custom(fn _session, _entry -> answer end) end
      lint = propose([call("lint")])

      plugins = [{First, note}, {Second, answer.({:deny, :no})}, {Watcher, lint}]
      assert {:write, draft} = Round.next(state(plugins), @at)

      assert [
               {1, :call_requested, _data},
               {2, :call_finished, %{call_id: 1}},
               {3, :custom, %{beside: 1}}
             ] = written(draft)

      plugins = [{First, note}, {Second, answer.({:hold, :wait})}, {Watcher, lint}]
      assert {:idle, _idle, draft} = Round.next(state(plugins), @at)
      assert draft.entries == []
    end
  end

  describe "a result" do
    @open [@input, Entry.call_requested("lint", %{})]

    test "that is denied is written as an error that says the call ran" do
      deny = before(fn _session, _entry -> {:deny, :too_long} end)
      result = Entry.call_finished(2, :ok, "x")

      assert {:ok, draft} = Round.take(state([{First, deny}], @open), result, @at)

      assert written(draft) == [
               {3, :call_finished,
                %{call_id: 2, outcome: :error, value: {:result_denied, :too_long}}}
             ]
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
    deny = before(fn _session, _entry -> {:deny, :model} end)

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
        before(fn session, entry ->
          if entry.data.executor == "deploy" and Shifu.Plugin.running?(session, "lint"),
            do: {:hold, :linting},
            else: {:ok, entry}
        end)

      plugins = [
        {First, gate},
        {Second, propose([call("lint", %{}, wake: false), call("deploy")])}
      ]

      assert {:write, draft} = Round.next(state(plugins), @at)

      assert written(draft) == [
               {1, :call_requested,
                %{executor: "lint", args: %{}, source: Second, meta: %{wake: false}}}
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
        if entry.type == :stop_requested, do: {:deny, :protected}, else: {:ok, entry}
      end

      plugins = [
        {First, propose([custom("note", nil), Entry.stop_requested(2)])},
        {Second, before(protect) ++ propose([call("lint")])}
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

    test "a call nobody registered an executor for never starts" do
      assert {:write, draft} = Round.next(state([{First, propose([call("search")])}]), @at)

      assert [
               _request,
               {2, :call_finished, %{call_id: 1, outcome: :error, value: :not_registered}}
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
                   callback: :next_step,
                   reason: {:invalid_proposal, ^reason, _value}
                 }
               ] = crashes(draft)

        assert draft.entries == []
      end
    end

    test "is nothing after a plugin broke" do
      for answer <- [fn _session -> raise "oops" end, fn _session -> {:propose, []} end] do
        plugins = [{First, step(answer)}, {Second, propose([call("lint")])}]

        assert {:idle, _idle, draft} = Round.next(state(plugins), @at)
        assert [%PluginCrash{plugin: First, callback: :next_step}] = crashes(draft)
        assert draft.state.broken == %{}
      end
    end

    test "is nothing if another plugin breaks on the proposal" do
      break = [apply_entry: fn _session, _entry -> :oops end]
      plugins = [{First, propose([call("lint")])}, {Second, break}]

      assert {:idle, _idle, draft} = Round.next(state(plugins), @at)
      assert [%PluginCrash{plugin: Second, reason: {:not_a_session, :oops}}] = crashes(draft)
    end
  end

  describe "a Run that is being stopped" do
    @stopping Enum.concat(@open, [Entry.stop_requested(:run, "s1")])

    test "ends once its foreground calls are finished, and asks nobody" do
      plugins = [{First, propose([call("lint")])}]

      assert {:idle, _idle, _draft} = Round.next(state(plugins, @stopping), @at)

      done = Enum.concat(@stopping, [Entry.call_finished(2, :cancelled, nil)])
      assert {:write, draft} = Round.next(state(plugins, done), @at)
      assert written(draft) == [{5, :run_finished, %{reason: :stopped}}]
      assert draft.state.session.run == nil
    end
  end

  describe "a call that gives up its result to a stop" do
    @calls [
      @input,
      Entry.call_requested("deploy", %{}, source: First),
      Entry.call_requested("model", %{}, source: First)
    ]

    test "ends together with the stop of the Run, and others don't" do
      draft = Round.force(state([First], @calls), [Entry.stop_requested(:run, "s1")], @at)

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

        for draft <- [proposed, Round.force(state, [stop], @at)],
            do:
              assert(for({_p, :call_finished, data} <- written(draft), do: data.call_id) == ended)
      end
    end

    test "goes on in the background when the Run is stopped" do
      moved = Enum.concat(@calls, [Entry.call_deferred(3, nil)])
      draft = Round.force(state([First], moved), [Entry.stop_requested(:run, "s1")], @at)
      assert [{5, :stop_requested, _data}] = written(draft)
    end
  end

  describe "a plugin that breaks on something that has to be written" do
    @broken [apply_entry: &__MODULE__.break_on_stop/2]

    def break_on_stop(_session, %{type: :stop_requested}), do: raise("oops")
    def break_on_stop(session, _entry), do: assign(session, :seen, true)

    test "is broken from then on, and holds up everything but a stop" do
      state = state([{First, @broken}, {Second, propose([call("lint")])}], @open)
      draft = Round.force(state, [Entry.stop_requested(:run, "s1")], @at)

      assert [{3, :stop_requested, _data}] = written(draft)
      assert [%PluginCrash{plugin: First} = crash] = crashes(draft)
      broken = draft.state
      assert State.blocked(broken) == crash

      # Told once is enough.
      assert {{:crash, ^crash}, draft} = Round.take(broken, Entry.input_received("m2", "hi"), @at)
      assert draft.notices == []

      draft = Round.force(broken, [Entry.call_finished(2, :cancelled, nil)], @at)
      assert draft.notices == []
      assert {:write, draft} = Round.next(draft.state, @at)
      assert [{5, :run_finished, _data}] = written(draft)

      assert {:idle, _idle, draft} = Round.next(draft.state, @at)
      assert draft.notices == []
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
      assert State.blocked(draft.state) == nil

      assert {:idle, _idle, _draft} = Round.next(draft.state, @at)
      assert {:ok, draft} = Round.take(draft.state, custom("x", nil), @at)
      assert draft.notices == []
    end

    test "is left out once it breaks on what to do next" do
      for answer <- [fn _session -> raise "oops" end, fn _session -> {:propose, [:lint]} end] do
        plugins = [skippable(step(answer)), {Second, propose([call("lint")])}]

        assert {:write, draft} = Round.next(state(plugins), @at)
        assert [{1, :call_requested, %{source: Second}}] = written(draft)
        assert Map.keys(draft.state.broken) == [Watcher]
      end
    end

    test "breaks if it writes assigns" do
      write = [apply_entry: fn session, _entry -> assign(session, :lint, :ok) end]

      assert {:ok, draft} = Round.take(state([skippable(write)]), @input, @at)
      assert [%PluginCrash{reason: :skippable_plugin_wrote_assigns}] = crashes(draft)
      assert draft.state.session.assigns == %{}
    end

    test "is not asked about extras after it broke on the original" do
      break = [apply_entry: fn _session, _entry -> raise "oops" end]

      assert {:ok, draft} = Round.take(state([{First, note("a")}, skippable(break)]), @input, @at)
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
        {:ok, [put_in(entry.data.args, :rewritten), custom("note", nil)]}
      end

      assert {:ok, draft} = ask([{First, before(look)}])
      assert_received {:asked, 2}
      assert draft.entries == []

      hold = before(fn _session, _entry -> {:hold, :paused} end)
      deny = before(fn _session, _entry -> {:deny, :no} end)
      assert ask([{First, hold}]) == {:hold, :paused}
      assert ask([{First, hold}, {Second, deny}]) == {:deny, :no}
    end

    test "needs every plugin to be working" do
      broken = before(fn _session, _entry -> raise "oops" end)
      assert {:crash, crash, draft} = ask([{First, broken}])
      assert crashes(draft) == [crash]

      state =
        Round.force(state([{First, @broken}], @open), [Entry.stop_requested(:run)], @at).state

      assert {:crash, _crash, draft} = Gate.ask_retry(Draft.new(state, @at), @retried)
      assert draft.notices == []
    end
  end
end
