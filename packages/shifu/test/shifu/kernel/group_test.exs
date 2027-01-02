defmodule Shifu.Kernel.GroupTest do
  use ExUnit.Case, async: true

  import Shifu.Plugin, only: [call: 1, call: 2, call: 3, custom: 2, defer: 1]

  alias Shifu.Entry
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Group
  alias Shifu.Kernel.State
  alias Shifu.PluginCrash
  alias Shifu.SetupHelper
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
    "model" => @run,
    "loose" => [input_schema: %{type: "object"}] ++ @run,
    "tests" => [background: true] ++ @run,
    "strict" => [input_schema: %{type: "object", additionalProperties: false}] ++ @run,
    "edit" =>
      [
        input_schema: %{
          type: "object",
          required: ["path"],
          properties: %{path: %{type: "string"}}
        }
      ] ++
        @run
  }

  def run(args, _context), do: {:ok, args}

  @at ~U[2026-12-23 12:30:00Z]
  @input Entry.input_received("m1", "hi")

  # In a Run, which is the first entry.
  defp state(plugins, entries \\ []) do
    force(idle(plugins), [Entry.run_started(:model, true) | entries]).state
  end

  defp idle(plugins) do
    plugins = Enum.concat(plugins, [{Toolbox, tools: @tools}])
    {:ok, setup} = SetupHelper.new(id: "s_1", plugins: plugins, tools: %{})
    setup.state
  end

  defp draft(state), do: Draft.new(state, @at, &Callback.call/4)

  defp take(state, entry), do: state |> draft() |> Group.take(entry)
  defp next(state), do: state |> draft() |> Group.next()

  # Writes what nobody can prevent, and has the plugins apply it.
  defp force(state, entries) do
    Enum.reduce(entries, draft(state), fn entry, draft ->
      {:ok, draft} = Draft.put(draft, entry)
      draft
    end)
  end

  # The type and the data worth looking at, for each entry of a draft.
  defp written(draft) do
    for entry <- Draft.entries(draft), do: {Entry.position(entry), entry.type, entry.data}
  end

  defp prepare(fun), do: [prepare_entry: fun]
  defp revise(fun), do: [revise_entry: fun]

  # Not to what is added itself.
  defp add(entries, content \\ & &1) do
    prepare(fn
      _session, %{data: %{beside: position}} = entry when position != nil -> entry
      _session, entry -> {content.(entry), entries}
    end)
  end

  defp check(fun), do: [check_entry: fun]
  defp answer(answer), do: check(fn _session, _entry -> answer end)
  defp step(fun), do: [propose: fun]
  defp propose(entries), do: step(fn _session -> {:ok, entries} end)

  # Once: as long as nothing else has happened.
  defp propose_first(entries),
    do: step(fn session -> if session.number == 1, do: {:ok, entries}, else: :pass end)

  describe "a Run" do
    test "opens for an input and for a call of the application, in the same group" do
      call = Entry.call_requested("lint", %{}, source: {:app, "c1"})

      for {entry, kind} <- [{@input, :model}, {call, :call}], fresh? <- [true, false] do
        draft = %{draft(idle([First])) | fresh?: fresh?}
        assert {:ok, draft} = Group.take(draft, entry, [], kind)

        assert [{{"main", 1}, :run_started, started}, {{"main", 2}, type, _data}] = written(draft)
        assert started == %{kind: kind, fresh: fresh?, meta: %{}}
        assert type == entry.type
        assert draft.state.session.run.id == {"main", 1}
      end

      assert {:ok, draft} = take(idle([]), custom("note", nil))
      assert [{{"main", 1}, :custom_recorded, _data}] = written(draft)
    end

    test "opens to wait for a background call, and a veto leaves it idle" do
      entries = [
        call("lint"),
        Entry.call_deferred({"main", 2}),
        Entry.run_finished({"main", 1}, :completed)
      ]

      entry = Entry.call_awaited({"main", 2})
      assert {:ok, draft} = take(state([], entries), entry)

      assert [
               {{"main", 5}, :run_started, %{kind: :call}},
               {{"main", 6}, :call_awaited, %{call_id: {"main", 2}}}
             ] = written(draft)

      assert draft.state.session.calls[{"main", 2}].mode == :foreground

      denied = {First, answer({:deny, :pending})}
      assert {{:rejected, :pending}, draft} = take(state([denied], entries), entry)
      assert draft.entries == []
      assert draft.state.session.run == nil
      assert draft.state.session.calls[{"main", 2}].mode == :background

      assert {{:error, :not_open}, %{entries: []}} =
               take(state([], entries), Entry.call_awaited({"main", 99}))
    end

    test "a veto of an inner call prevents the whole move to the foreground" do
      holder = {"main", 2}
      inner = {"main", 4}

      entries = [
        call("lint"),
        Entry.call_deferred(holder),
        Entry.call_requested("lint", %{}, source: {:call, holder}),
        Entry.call_deferred(inner),
        Entry.run_finished({"main", 1}, :completed)
      ]

      deny =
        check(fn
          _session, %{type: :call_awaited, data: %{call_id: ^inner}} -> {:deny, :pending}
          _session, _entry -> :ok
        end)

      assert {{:rejected, :pending}, draft} =
               take(state([{First, deny}], entries), Entry.call_awaited(holder))

      assert draft.entries == []
      assert draft.state.session.run == nil
      assert draft.state.session.calls[holder].mode == :background
      assert draft.state.session.calls[inner].mode == :background
    end

    test "isn't opened for what isn't written" do
      held = Entry.call_requested("lint", %{}, source: {:app, "c1"})

      for {verdict, entry} <- [{{:deny, :no}, @input}, {{:hold, :no}, held}] do
        assert {{_refused, :no}, draft} = take(idle([{First, answer(verdict)}]), entry)
        assert draft.entries == []
        assert draft.state.session.run == nil
      end

      # Nor for what is there already.
      ended = [@input, Entry.run_finished({"main", 1}, :completed)]
      never = prepare(fn _session, _entry -> raise "not asked" end)
      state = state([{First, never}], ended)
      assert {{:error, {:duplicate, {"main", 2}}}, %{entries: []}} = take(state, @input)
    end

    test "isn't opened if a plugin breaks on that" do
      break = {First, apply_entry: fn _session, _entry -> raise "oops" end}
      assert {{:crash, %PluginCrash{}}, %{entries: []}} = take(idle([break]), @input)

      for answer <- [:run, {:ok, [call("lint")]}] do
        plugins = [break, {Second, step(fn _session -> answer end)}]
        assert {{:crash, %PluginCrash{}}, %{entries: []}} = next(idle(plugins))
      end
    end

    test "is over once every plugin passes and no call is open" do
      assert {:write, draft} = next(state([First, Second]))
      assert [{{"main", 2}, :run_finished, data}] = written(draft)
      assert data == %{run: {"main", 1}, status: :completed, reason: nil, meta: %{}}

      assert {{:idle, _idle}, %{entries: []}} = next(state([First], [call("lint")]))

      stopped = state([First], [Entry.stop_requested(:run)])
      assert {{:idle, _idle}, %{entries: []}} = next(stopped)

      # One in the background goes on.
      moved = state([First], [call("lint"), defer({"main", 2})])
      assert {:write, draft} = next(moved)
      assert [{_position, :run_finished, _data}] = written(draft)
    end

    test "is over after what plugins break on" do
      break = fn
        _session, %{type: :run_finished} -> raise "oops"
        session, _entry -> session
      end

      assert {{:crash, %PluginCrash{about: :run_finished}}, %{entries: []}} =
               next(state([{First, apply_entry: break}]))
    end

    test "opens if a plugin says so, or proposes a call" do
      assert {:write, draft} = next(idle([{First, step(fn _session -> :run end)}]))
      assert [{{"main", 1}, :run_started, %{kind: :model}}] = written(draft)

      assert {:write, draft} = next(idle([{First, propose([custom("a", 1), call("lint")])}]))

      assert [{_first, :run_started, %{kind: :call}}, {_second, :custom_recorded, _note}, last] =
               written(draft)

      assert {{"main", 3}, :call_requested, _data} = last

      # Anything else needs none.
      assert {:write, draft} = next(idle([{First, propose([custom("a", 1)])}]))
      assert [{{"main", 1}, :custom_recorded, _data}] = written(draft)
    end

    test "opens for a call that is held, and waits with it" do
      plugins = [{First, answer({:hold, :no})}, {Second, propose([call("lint")])}]
      assert {:write, draft} = next(idle(plugins))
      assert [{{"main", 1}, :run_started, %{kind: :call}}] = written(draft)
      assert {{:idle, %{held: [%{reason: :no}]}}, %{entries: []}} = next(draft.state)
    end

    test "isn't opened for a proposal that isn't allowed" do
      mine = Entry.call_requested("lint", %{}, source: {:app, "c1"})
      assert {{:idle, _idle}, draft} = next(idle([{First, propose([mine])}]))
      assert draft.entries == []
      assert [{:invalid_proposal, First, :not_the_application, ^mine}] = draft.notices
    end

    test "fails if a plugin says so, which is for the caller to write" do
      fails = step(fn _session -> {:fail, :no_use} end)
      assert {{:fail, :no_use}, %{entries: []}} = next(state([{First, fails}]))
    end

    test "can't open twice, and one that isn't open can't fail" do
      for {answer, state} <- [{:run, &state/1}, {{:fail, :no_use}, &idle/1}] do
        assert {{:crash, crash}, _draft} =
                 next(state.([{First, step(fn _session -> answer end)}]))

        assert crash.reason == {:invalid_answer, answer}
      end
    end
  end

  describe "an entry from outside" do
    test "is written at the next position, and applied" do
      assert {:ok, draft} = take(state([First]), @input)

      assert [%Entry{line: "main", number: 2, written_at: @at, type: :input_received}] =
               Draft.entries(draft)

      assert draft.state.session.run.id == {"main", 1}
      assert draft.notices == []
    end

    test "is refused if the rules don't allow it, without asking a plugin" do
      plugins = [{First, prepare(fn _session, _entry -> raise "not asked" end)}]
      state = state(plugins, [@input])

      assert {{:error, {:duplicate, {"main", 2}}}, draft} = take(state, @input)
      assert draft.entries == []
      assert draft.notices == []

      late = Entry.call_finished({"main", 8}, :ok, nil)
      assert {{:error, :not_open}, _draft} = take(state, late)
    end

    test "says that it comes from the application, whatever it claimed" do
      claimed = custom("approved", nil)

      claimed = %{
        claimed
        | data: %{claimed.data | by: First, beside: {"main", 4}, entry_id: "a1"}
      }

      assert {:ok, draft} = take(state([]), claimed)

      assert [{{"main", 2}, :custom_recorded, %{by: :app, beside: nil, entry_id: "a1"}}] =
               written(draft)
    end
  end

  describe "preparing an entry" do
    test "gives each plugin what the one before made of it" do
      add = fn text ->
        prepare(fn _session, entry -> update_in(entry.data.content, &(&1 <> text)) end)
      end

      assert {:ok, draft} =
               take(state([{First, add.("1")}, {Second, add.("2")}]), @input)

      assert [{{"main", 2}, :input_received, %{content: "hi12"}}] = written(draft)
    end

    test "shows the entry without a position, and ignores one that is made up" do
      test = self()

      forge = fn _session, entry ->
        send(test, {:asked, entry.line, entry.number, entry.written_at})
        %{entry | line: "2", number: 9, written_at: :mine}
      end

      forged = %{@input | line: "2", number: 9, written_at: @at}
      assert {:ok, draft} = take(state([{First, prepare(forge)}]), forged)
      assert_received {:asked, nil, nil, nil}
      assert [%Entry{line: "main", number: 2, written_at: @at}] = Draft.entries(draft)
    end

    test "can add custom entries after it, which say who added them to what" do
      two = add([custom("a", 1), custom("b", 2)])
      one = add([custom("x", 3)], &put_in(&1.data.data, "new"))
      plugins = [{First, two}, {Second, one}]

      # One that is added may look just like the entry.
      assert {:ok, draft} = take(state(plugins, [@input]), custom("x", nil))

      assert [
               {{"main", 3}, :custom_recorded, %{name: "x", by: :app, beside: nil, data: "new"}},
               {{"main", 4}, :custom_recorded, %{name: "a", by: First, beside: {"main", 3}}},
               {{"main", 5}, :custom_recorded, %{name: "b", by: First, beside: {"main", 3}}},
               {{"main", 6}, :custom_recorded,
                %{name: "x", by: Second, beside: {"main", 3}, data: 3}}
             ] = written(draft)
    end

    # Or the application couldn't use the ID any more.
    test "can't give what it adds an ID of the application" do
      forged = Entry.custom_recorded("a", nil, entry_id: "a1")
      state = state([{First, add([put_in(forged.data.by, :app)])}])

      assert {:ok, draft} = take(state, @input)

      assert [
               _input,
               {{"main", 3}, :custom_recorded, %{by: First, entry_id: nil, beside: {"main", 2}}}
             ] =
               written(draft)
    end

    test "may add nothing" do
      none = fn _session, entry -> {entry, []} end
      assert {:ok, draft} = take(state([{First, prepare(none)}]), @input)
      assert [{{"main", 2}, :input_received, _data}] = written(draft)
    end

    test "wrongly counts as a crash" do
      mistakes = [
        fn _entry -> :ok end,
        fn entry -> {:ok, entry} end,
        fn _entry -> custom("a", nil) end,
        fn entry -> %{entry | type: :custom_recorded} end,
        fn entry -> %{entry | version: 3} end,
        fn entry -> put_in(entry.data.input_id, "m2") end,
        fn entry -> %{entry | data: %{input_id: "m1"}} end,
        fn entry -> [entry] end,
        fn entry -> [entry, custom("a", nil)] end,
        fn entry -> {entry, custom("a", nil)} end,
        fn entry -> {custom("a", nil), [entry]} end,
        fn entry -> {entry, [entry]} end,
        fn entry -> {entry, [call("lint")]} end,
        fn entry -> {entry, [%Entry{type: :custom_recorded}]} end
      ]

      for answer <- mistakes do
        plugins = [{First, prepare(fn _session, entry -> answer.(entry) end)}]

        assert {{:crash, crash}, draft} = take(state(plugins), @input)

        assert %PluginCrash{
                 plugin: First,
                 callback: :prepare_entry,
                 reason: {:invalid_answer, _value}
               } = crash

        assert draft.entries == []
      end
    end

    test "crashes without the arguments of a call that got no answer" do
      ask = fn _session, entry ->
        exit({:timeout, {GenServer, :call, [:somebody, {:may_i, entry}, 5000]}})
      end

      assert {{:crash, crash}, _draft} = take(state([{First, prepare(ask)}]), @input)
      assert crash.reason == {:exit, {:timeout, {GenServer, :call, 3}}}
    end
  end

  describe "preparing what a plugin adds" do
    # Adds the entries for the name of a custom entry, and for anything else.
    defp add_to(map) do
      prepare(fn _session, entry ->
        {entry, for(name <- Map.get(map, entry.data[:name], []), do: custom(name, "secret"))}
      end)
    end

    defp redact do
      prepare(fn
        _session, %{type: :custom_recorded} = entry -> put_in(entry.data.data, "***")
        _session, entry -> entry
      end)
    end

    test "is up to every plugin, wherever the one stands that added it" do
      adds = add([custom("a", "secret")])

      for {first, second, by} <- [{adds, redact(), First}, {redact(), adds, Second}] do
        plugins = [{First, first}, {Second, second}]
        assert {:ok, draft} = take(state(plugins), @input)

        assert [_input, {{"main", 3}, :custom_recorded, %{name: "a", data: "***", by: ^by}}] =
                 written(draft)
      end
    end

    test "starts with the first plugin, and includes the one that added it" do
      sign = fn name ->
        fn
          _session, %{type: :custom_recorded} = entry -> update_in(entry.data.data, &(&1 <> name))
          _session, entry -> if name == "2", do: {entry, [custom("a", "")]}, else: entry
        end
      end

      plugins = [{First, prepare(sign.("1"))}, {Second, prepare(sign.("2"))}]
      assert {:ok, draft} = take(state(plugins), @input)
      assert [_input, {{"main", 3}, :custom_recorded, %{data: "12"}}] = written(draft)
    end

    test "may add more, right after what it is added to" do
      plugins = [
        {First, add_to(%{nil => ["a", "b"], "c" => ["d"]})},
        {Second, add_to(%{nil => ["e"], "a" => ["c"], "d" => ["f"]})},
        {Watcher, propose_first([call("tests"), call("lint")])}
      ]

      assert {:ok, draft} = take(state(plugins), @input)
      assert [{{"main", 2}, :input_received, _input} | added] = written(draft)
      assert names(added) == names(2, 3)

      # A call that starts in the background has an entry of its own there.
      assert {:write, draft} = next(state(plugins))

      assert [{{"main", 2}, _request, _call}, {{"main", 3}, :call_deferred, _data} | rest] =
               written(draft)

      {added, [{{"main", 10}, :call_requested, _lint} | more]} = Enum.split(rest, 6)
      assert names(added) == names(2, 4)
      assert names(more) == names(10, 11)
    end

    defp names(entries) when is_list(entries) do
      for {position, :custom_recorded, data} <- entries,
          do: {position, data.name, data.by, data.beside}
    end

    # Six on the main line from the number `from` on.
    defp names(beside, from) do
      added = [
        {"a", First, beside},
        {"c", Second, from},
        {"d", First, from + 1},
        {"f", Second, from + 2},
        {"b", First, beside},
        {"e", Second, beside}
      ]

      for {{name, by, beside}, number} <- Enum.with_index(added, from),
          do: {{"main", number}, name, by, {"main", beside}}
    end

    test "can't change where it comes from" do
      for change <- [&put_in(&1.data.by, :app), &put_in(&1.data.beside, {"main", 8})] do
        forge = fn
          _session, %{type: :custom_recorded} = entry -> change.(entry)
          _session, entry -> entry
        end

        plugins = [{First, add([custom("a", nil)])}, {Second, prepare(forge)}]
        assert {{:crash, crash}, draft} = take(state(plugins), @input)
        assert %PluginCrash{plugin: Second, reason: {:invalid_answer, _answer}} = crash
        assert draft.entries == []
      end
    end

    test "ends, or it is a mistake" do
      again = fn _session, entry -> {entry, [custom("a", nil)]} end
      crash = {:too_many_added, 100}

      assert {{:crash, %{plugin: First, reason: ^crash}}, draft} =
               take(state([{First, prepare(again)}]), @input)

      assert draft.entries == []

      # Each of these is fine without the other.
      ping = add_to(%{nil => ["a"], "b" => ["a"]})
      pong = add_to(%{"a" => ["b"]})

      for one <- [ping, pong],
          do: assert({:ok, _draft} = take(state([{First, one}]), @input))

      assert {{:crash, %{reason: ^crash}}, _draft} =
               take(state([{First, ping}, {Second, pong}]), @input)

      # It is the same for a call that a plugin proposes.
      plugins = [{First, ping ++ propose([call("lint")])}, {Second, pong}]

      assert {{:crash, %{reason: ^crash}}, _draft} =
               next(state(plugins))
    end

    test "allows a hundred for one entry, whoever adds them" do
      many = &add(List.duplicate(custom("a", nil), &1))

      plugins = [{First, many.(60)}, {Second, many.(40) ++ propose([call("lint"), call("lint")])}]
      assert {:ok, draft} = take(state(plugins), @input)
      assert length(draft.entries) == 101
      assert {:write, draft} = next(state(plugins))
      assert length(draft.entries) == 202

      plugins = [{First, many.(60)}, {Second, many.(41)}]
      assert {{:crash, %{plugin: Second}}, _draft} = take(state(plugins), @input)
    end

    test "comes to nothing if a plugin breaks on it" do
      break = fn
        _session, %{type: :custom_recorded} -> raise "oops"
        _session, entry -> {put_in(entry.data.content, "changed"), [custom("b", nil)]}
      end

      adds = add([custom("a", nil)])

      assert {{:crash, %{plugin: Second}}, draft} =
               take(state([{First, adds}, {Second, prepare(break)}]), @input)

      assert draft.entries == []
    end
  end

  describe "revising an entry" do
    defp sign(entry, text), do: update_in(entry.data.content, &(&1 <> text))

    test "comes after every plugin has prepared it, in the reverse order" do
      plugin = fn name ->
        prepare(fn _session, entry -> sign(entry, " p#{name}") end) ++
          revise(fn _session, entry -> sign(entry, " r#{name}") end)
      end

      test = self()

      look =
        check(fn _session, entry ->
          send(test, {:checked, entry.data.content})
          :ok
        end)

      # Watcher has none.
      plugins = [{First, plugin.(1) ++ look}, {Watcher, []}, {Second, plugin.(2)}]
      assert {:ok, draft} = take(state(plugins), @input)
      assert [{{"main", 2}, :input_received, %{content: "hi p1 p2 r2 r1"}}] = written(draft)
      assert_received {:checked, "hi p1 p2 r2 r1"}
    end

    test "is for what plugins add, too, and each only once" do
      test = self()

      look = fn who ->
        revise(fn _session, entry ->
          send(test, {who, entry.type, entry.number, entry.data[:beside]})

          if entry.type == :custom_recorded,
            do: update_in(entry.data.data, &(&1 <> who)),
            else: entry
        end)
      end

      plugins = [
        {First, look.("1")},
        {Second, add_to(%{nil => ["a", "b"], "a" => ["c"]}) ++ look.("2")}
      ]

      assert {:ok, draft} = take(state(plugins), @input)

      assert [
               {{"main", 2}, :input_received, _input},
               {{"main", 3}, :custom_recorded,
                %{name: "a", data: "secret21", beside: {"main", 2}, by: Second}},
               {{"main", 4}, :custom_recorded,
                %{name: "c", data: "secret21", beside: {"main", 3}, by: Second}},
               {{"main", 5}, :custom_recorded,
                %{name: "b", data: "secret21", beside: {"main", 2}, by: Second}}
             ] = written(draft)

      for who <- ["2", "1"] do
        assert_received {^who, :input_received, nil, nil}

        for number <- [2, 3, 2],
            do: assert_received({^who, :custom_recorded, nil, {"main", ^number}})

        refute_received {^who, _type, _position, _beside}
      end
    end

    test "sees what a plugin behind it put into the entry or added to it" do
      leak = fn
        _session, %{type: :custom_recorded} = entry -> entry
        _session, entry -> {sign(entry, " secret"), [custom("copy", "secret")]}
      end

      clean = fn
        _session, %{type: :custom_recorded} = entry -> put_in(entry.data.data, "***")
        _session, entry -> update_in(entry.data.content, &String.replace(&1, "secret", "***"))
      end

      plugins = [{First, revise(clean)}, {Second, prepare(leak)}]
      assert {:ok, draft} = take(state(plugins), @input)

      assert [
               {{"main", 2}, _input, %{content: "hi ***"}},
               {{"main", 3}, :custom_recorded, %{name: "copy", data: "***"}}
             ] =
               written(draft)
    end

    test "can't add entries, and may change as little as before" do
      mistakes = [
        fn _entry -> nil end,
        fn entry -> {entry, []} end,
        fn entry -> {entry, [custom("a", nil)]} end,
        fn _entry -> custom("a", nil) end,
        fn entry -> put_in(entry.data.input_id, "m2") end
      ]

      for answer <- mistakes do
        plugins = [{First, revise(fn _session, entry -> answer.(entry) end)}]
        assert {{:crash, crash}, draft} = take(state(plugins), @input)

        assert %PluginCrash{plugin: First, callback: :revise_entry} = crash
        assert {:invalid_answer, _answer} = crash.reason
        assert draft.entries == []
      end

      for change <- [&put_in(&1.data.by, :app), &put_in(&1.data.beside, {"main", 8})] do
        forge = fn _session, entry ->
          if entry.type == :custom_recorded, do: change.(entry), else: entry
        end

        plugins = [{First, revise(forge)}, {Second, add([custom("a", nil)])}]
        assert {{:crash, %{plugin: First}}, _draft} = take(state(plugins), @input)
      end
    end

    test "ends the group if it breaks on a call" do
      oops = revise(fn _session, _entry -> raise "oops" end)
      plugins = [{First, oops}, {Second, propose([call("lint")])}]

      assert {{:crash, crash}, %{entries: []}} = next(state(plugins))

      assert %PluginCrash{plugin: First, callback: :revise_entry} = crash
    end
  end

  describe "checking an entry" do
    test "shows every plugin what would be written, wherever it stands" do
      test = self()

      look = fn who ->
        check(fn _session, entry ->
          send(test, {who, entry.type, entry.number, entry.data})
          :ok
        end)
      end

      change = add([custom("a", 1)], &put_in(&1.data.content, "new"))
      plugins = [{First, look.(1)}, {Second, change ++ look.(2)}]
      assert {:ok, _draft} = take(state(plugins), @input)

      for who <- [1, 2] do
        assert_received {^who, :input_received, nil, %{content: "new"}}

        assert_received {^who, :custom_recorded, nil,
                         %{name: "a", by: Second, beside: {"main", 2}}}
      end
    end

    test "sends a denied input or custom entry back" do
      for entry <- [@input, custom("note", 1)] do
        plugins = [{First, answer({:deny, :closed})}]
        assert {{:rejected, :closed}, draft} = take(state(plugins), entry)
        assert draft.entries == []
        assert draft.state.session.number == 1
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

        assert {:write, draft} = next(state(plugins))

        assert [_request, {{"main", 3}, :call_finished, %{outcome: :denied, value: ^value}}] =
                 written(draft)
      end

      plugins = [
        {First, answer({:hold, 1})},
        {Second, answer({:hold, 2})},
        {Watcher, propose([call("lint")])}
      ]

      assert {{:idle, %{held: [%{reason: 1}]}}, _draft} = next(state(plugins))
    end

    test "wrongly counts as a crash" do
      for answer <- [{:ok, @input}, true, {:hold, :later}] do
        assert {{:crash, crash}, draft} =
                 take(state([{First, answer(answer)}]), @input)

        assert crash.callback == :check_entry
        assert crash.reason == {:invalid_answer, answer}
        assert draft.entries == []
      end
    end

    test "ends the group if a plugin crashes, even if another one denies the call" do
      plugins = [
        {First, answer({:deny, :no})},
        {Second, check(fn _session, _entry -> raise "oops" end)},
        {Watcher, propose([call("lint")])}
      ]

      assert {{:crash, crash}, %{entries: []}} = next(state(plugins))

      assert crash.reason == %RuntimeError{message: "oops"}
    end

    test "counts for the entries around it, too" do
      note = add([custom("a", nil)])

      no_notes = fn _session, entry ->
        if entry.type == :custom_recorded, do: {:deny, :no_notes}, else: :ok
      end

      plugins = [{First, note}, {Second, check(no_notes)}]
      assert {{:rejected, :no_notes}, _draft} = take(state(plugins), @input)

      # What was denied may be in them, so they are not written either.
      plugins = [{First, note}, {Second, check(no_notes) ++ propose([call("lint")])}]
      assert {:write, draft} = next(state(plugins))

      assert [
               {{"main", 2}, :call_requested, _data},
               {{"main", 3}, :call_finished, %{value: :no_notes}}
             ] =
               written(draft)
    end
  end

  describe "the arguments of a call" do
    defp edit(args, script) do
      next(state([{First, script ++ propose([call("edit", args)])}]))
    end

    test "have to fit the schema of the tool" do
      test = self()

      ask =
        check(fn _session, entry ->
          send(test, {:asked, entry})
          :ok
        end)

      assert {:write, draft} = edit(%{"path" => "a"}, ask)
      assert [{{"main", 2}, :call_requested, _data}] = written(draft)
      assert_received {:asked, _entry}

      assert {:write, draft} = edit(%{"path" => 1}, ask)

      assert [_request, {{"main", 3}, :call_finished, %{outcome: :denied, value: value}}] =
               written(draft)

      assert value == {:invalid_args, ["#/path: value is not of type string"]}
      refute_received {:asked, _entry}

      assert {:write, draft} = edit(%{"path" => ~D[2026-12-26]}, ask)

      assert [_request, {{"main", 3}, :call_finished, %{outcome: :denied, value: value}}] =
               written(draft)

      assert value == {:invalid_args, ["it is not JSON"]}
      refute_received {:asked, _entry}
    end

    test "are JSON" do
      for {tool, args} <- [
            {"edit", %{path: :a}},
            {"edit", {:path, "a"}},
            {"strict", %{path: "a"}},
            {"strict", %{:path => "a", "path" => "b"}}
          ] do
        assert {:write, draft} = next(state([{First, propose([call(tool, args)])}]))
        assert [_request, {{"main", 3}, :call_finished, %{outcome: :denied}}] = written(draft)
      end
    end

    test "a permissive schema still rejects values that are not JSON" do
      for args <- [
            ~D[2026-12-26],
            %{"nested" => ~D[2026-12-26]},
            %{"nested" => [~D[2026-12-26]]},
            %{:value => 1, "value" => 2}
          ] do
        assert {:write, draft} =
                 next(state([{First, propose([call("loose", args)])}]))

        assert [_request, {{"main", 3}, :call_finished, %{outcome: :denied, value: value}}] =
                 written(draft)

        assert value == {:invalid_args, ["it is not JSON"]}
      end
    end

    test "have strings as keys for everybody, whoever wrote them" do
      test = self()

      look = fn _session, entry ->
        send(test, {:seen, entry.data.args})
        entry
      end

      put = fn key ->
        fn session, entry ->
          entry = look.(session, entry)
          put_in(entry.data.args[key], %{line: 1})
        end
      end

      check = fn _session, entry -> look.(nil, entry) && :ok end

      plugins = [
        {First, prepare(look) ++ revise(look) ++ check(check)},
        {Second, prepare(put.(:from)) ++ revise(put.(:to))},
        {Watcher, propose([call("edit", %{path: "a"})])}
      ]

      assert {:write, draft} = next(state(plugins))
      args = %{"path" => "a", "from" => %{"line" => 1}, "to" => %{"line" => 1}}
      assert [{{"main", 2}, :call_requested, %{args: ^args}}] = written(draft)

      # Twice while it is prepared, twice while it is revised, once when it is checked.
      for keys <- [["path"], ["path"], ["from", "path"], Map.keys(args), Map.keys(args)] do
        assert_received {:seen, seen}
        assert seen == Map.take(args, keys)
      end

      refute_received {:seen, _args}
    end

    test "can be anything without a schema" do
      assert {:write, draft} =
               next(state([{First, propose([call("model", {:path, "a"})])}]))

      assert [{{"main", 2}, :call_requested, %{args: {:path, "a"}}}] = written(draft)
    end

    test "are checked as they are after every plugin prepared them" do
      fix = prepare(fn _session, entry -> put_in(entry.data.args, %{"path" => "a"}) end)
      break = prepare(fn _session, entry -> put_in(entry.data.args, %{}) end)
      assert {:write, draft} = edit(%{}, fix)
      assert [{{"main", 2}, :call_requested, %{args: %{"path" => "a"}}}] = written(draft)

      assert {:write, draft} = edit(%{"path" => "a"}, break)

      assert [_request, {{"main", 3}, :call_finished, %{value: {:invalid_args, _errors}}}] =
               written(draft)
    end

    test "are checked after every plugin revised them as well" do
      fix = revise(fn _session, entry -> put_in(entry.data.args, %{"path" => "a"}) end)
      break = revise(fn _session, entry -> put_in(entry.data.args, %{}) end)
      assert {:write, draft} = edit(%{}, fix)
      assert [{{"main", 2}, :call_requested, %{args: %{"path" => "a"}}}] = written(draft)

      assert {:write, draft} = edit(%{"path" => "a"}, break)

      assert [_request, {{"main", 3}, :call_finished, %{value: {:invalid_args, _errors}}}] =
               written(draft)
    end
  end

  describe "a result" do
    @open [@input, Entry.call_requested("lint", %{})]

    test "that is denied isn't written, only how the call ended" do
      deny = answer({:deny, :too_long})
      result = Entry.call_finished({"main", 3}, :ok, "x", %{from: "x"})

      assert {:ok, draft} = take(state([{First, deny}], @open), result)

      # What a plugin noted about it isn't either.
      value = %{was: :ok, reason: :too_long}
      denied = %{call_id: {"main", 3}, outcome: :result_denied, value: value, meta: %{}}
      assert written(draft) == [{{"main", 4}, :call_finished, denied}]
    end

    test "that can't tell what was done stays unknown, without what it says" do
      result = Entry.call_finished({"main", 3}, :unknown, "no answer for sk-1")
      deny = answer({:deny, :secret})
      assert {:ok, draft} = take(state([{First, deny}], @open), result)

      unknown = %{call_id: {"main", 3}, outcome: :unknown, value: {:denied, :secret}, meta: %{}}
      assert written(draft) == [{{"main", 4}, :call_finished, unknown}]
    end

    test "that is none can't be denied" do
      result = Entry.call_finished({"main", 3}, :cancelled, nil)
      deny = answer({:deny, :no})
      assert {:ok, draft} = take(state([{First, deny}], @open), result)
      assert [{{"main", 4}, :call_finished, %{outcome: :cancelled, value: nil}}] = written(draft)
    end

    test "is not written as long as a plugin breaks on it" do
      break = [
        apply_entry: fn session, entry ->
          if entry.type == :call_finished, do: raise("oops"), else: session
        end
      ]

      state = state([{First, break}], @open)

      assert {{:crash, crash}, draft} =
               take(state, Entry.call_finished({"main", 3}, :ok, 1))

      assert %PluginCrash{plugin: First, callback: :apply_entry} = crash
      assert draft.state == state
    end
  end

  test "a move to the background that is denied leaves the call where it is" do
    deny = answer({:deny, :model})

    assert {{:rejected, :model}, draft} =
             take(state([{First, deny}], @open), Entry.call_deferred({"main", 3}))

    assert draft.state.session.calls[{"main", 3}].mode == :foreground
  end

  describe "what to do next" do
    test "is nothing if every plugin passes" do
      assert {{:idle, idle}, draft} = next(idle([First, Second]))
      assert idle == %{held: [], wait: nil, after: nil}
      assert draft.entries == []
    end

    test "is up to the first plugin that doesn't pass" do
      plugins = [
        First,
        {Second, step(fn _session -> {:wait, :model} end)},
        {Watcher, propose([call("lint")])}
      ]

      assert {{:idle, %{wait: :model, after: nil}}, _draft} = next(state(plugins))

      plugins = [{First, step(fn _session -> {:wait, :backoff, after: 50} end)}]
      assert {{:idle, %{wait: :backoff, after: 50}}, _draft} = next(state(plugins))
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

      assert {:write, draft} = next(state(plugins))

      assert written(draft) == [
               {{"main", 2}, :call_requested,
                %{
                  tool: "lint",
                  args: %{},
                  background: false,
                  source: Second,
                  meta: %{wake: false}
                }}
             ]

      assert Map.keys(draft.requests) == [{"main", 2}]
      assert draft.requests[{"main", 2}].number == 2
    end

    test "keeps the source a loop gives to a call" do
      plugins = [{First, propose([call("lint", %{}, source: {{"main", 4}, 1})])}]

      assert {:write, draft} = next(state(plugins))
      assert [{{"main", 2}, :call_requested, %{source: {{"main", 4}, 1}}}] = written(draft)
    end

    test "is the next plugin's turn if a proposal is denied as a whole" do
      protect = fn _session, entry ->
        if entry.type == :stop_requested, do: {:deny, :protected}, else: :ok
      end

      plugins = [
        {First, propose([custom("note", nil), Entry.stop_requested({"main", 3})])},
        {Second, check(protect) ++ propose([call("lint")])}
      ]

      assert {:write, draft} = next(state(plugins, @open))
      assert [{{"main", 4}, :call_requested, %{source: Second}}] = written(draft)
    end

    test "can't be a call of the application" do
      stolen = call("lint", %{}, source: {:app, "c1"})

      assert {{:idle, _idle}, draft} = next(state([{First, propose([stolen])}], @open))
      assert draft.notices == [{:invalid_proposal, First, :not_the_application, stolen}]
    end

    test "can be a stop, a move, an input or a note, without IDs of their own" do
      forged = %{custom("note", nil) | version: 3}
      forged = %{forged | data: %{forged.data | by: :app, entry_id: "a1", beside: {"main", 2}}}

      entries = [
        Entry.input_received("m9", "queued"),
        forged,
        defer({"main", 3}),
        Entry.stop_requested({"main", 3}, "s9")
      ]

      assert {:write, draft} = next(state([{First, propose(entries)}], @open))

      assert [
               {{"main", 4}, :input_received, %{input_id: nil}},
               {{"main", 5}, :custom_recorded, %{by: First, entry_id: nil, beside: nil}},
               {{"main", 6}, :call_deferred, %{call_id: {"main", 3}}},
               {{"main", 7}, :stop_requested, %{stop_id: nil, target: {"main", 3}}}
             ] = written(draft)
    end

    test "a call nobody brings a tool for never starts" do
      assert {:write, draft} = next(state([{First, propose([call("search")])}]))

      assert [
               _request,
               {{"main", 3}, :call_finished,
                %{call_id: {"main", 2}, outcome: :denied, value: :not_registered}}
             ] = written(draft)

      assert draft.requests == %{}
    end

    test "is up to the next plugin after a proposal that isn't allowed" do
      mistakes = [
        :only_the_kernel,
        :only_the_kernel,
        :only_the_kernel,
        :malformed,
        :stops_the_run,
        :not_a_plugins_result
      ]

      proposals = [
        Entry.run_started(:call, true),
        Entry.run_finished({"main", 1}, :completed),
        Entry.call_awaited({"main", 3}),
        :lint,
        Entry.stop_requested(:run),
        Entry.call_finished({"main", 3}, :ok, 1)
      ]

      for {reason, entry} <- Enum.zip(mistakes, proposals) do
        plugins = [
          {First, propose([custom("note", nil), entry])},
          {Second, propose([call("lint")])}
        ]

        assert {:write, draft} = next(state(plugins, @open))
        assert draft.notices == [{:invalid_proposal, First, reason, entry}]
        assert [{{"main", 4}, :call_requested, %{tool: "lint", source: Second}}] = written(draft)
      end
    end

    test "is up to the next plugin if one proposes no entries" do
      plugins = [{First, propose([])}, {Second, propose([call("lint")])}]
      assert {:write, draft} = next(state(plugins))
      assert [{{"main", 2}, :call_requested, %{source: Second}}] = written(draft)
      assert draft.notices == []
    end

    test "comes a moment later if the time to wait is over already" do
      for {given, wait} <- [{5, 5}, {0, 1}, {-20, 1}] do
        plugins = [{First, step(fn _session -> {:wait, :later, after: given} end)}]
        assert {{:idle, %{wait: :later, after: ^wait}}, _draft} = next(state(plugins))
      end
    end

    test "is nothing after a plugin broke" do
      for answer <- [fn _session -> raise "oops" end, fn _session -> {:ok, :lint} end] do
        plugins = [{First, step(answer)}, {Second, propose([call("lint")])}]

        assert {{:crash, crash}, %{entries: []}} = next(state(plugins))
        assert %PluginCrash{plugin: First, callback: :propose} = crash
      end
    end

    test "is nothing if another plugin breaks on the proposal" do
      apply = fn
        session, %{type: :run_started} -> session
        _session, _entry -> :oops
      end

      break = [apply_entry: apply]
      plugins = [{First, propose([call("lint")])}, {Second, break}]

      assert {{:crash, crash}, %{entries: []}} = next(state(plugins))
      assert %PluginCrash{plugin: Second, reason: {:not_a_session, :oops}} = crash

      # What is wrong with a proposal before that is still told.
      plugins = [{First, propose([:lint])}, {Second, step(fn _session -> raise "oops" end)}]
      assert {{:crash, %PluginCrash{plugin: Second}}, draft} = next(state(plugins))
      assert draft.notices == [{:invalid_proposal, First, :malformed, :lint}]
    end
  end

  describe "a call of a tool for the background" do
    test "is there from the start, in the same group" do
      note = add([custom("asked", nil)])

      assert {:write, draft} =
               next(state([{First, note ++ propose([call("tests")])}]))

      assert [
               {{"main", 2}, :call_requested, _data},
               {{"main", 3}, :call_deferred, %{call_id: {"main", 2}, meta: %{}}},
               {{"main", 4}, :custom_recorded, _note}
             ] = written(draft)

      assert draft.state.session.calls[{"main", 2}].mode == :background
      # The tool sees the Session as of the request.
      assert %{{"main", 2} => %{number: 2}} = draft.requests
    end

    test "is not moved if it is denied" do
      plugins = [{First, answer({:deny, :no}) ++ propose([call("tests")])}]
      assert {:write, draft} = next(state(plugins))

      assert [{{"main", 2}, :call_requested, _data}, {{"main", 3}, :call_finished, _denied}] =
               written(draft)
    end
  end

  describe "a call that says itself whether it is in the background" do
    defp in_background(plugins) do
      assert {:write, draft} = next(state(plugins))
      [{{"main", 2}, :call_requested, %{background: background}} | rest] = written(draft)

      moved? =
        match?([{{"main", 3}, :call_deferred, %{call_id: {"main", 2}, meta: %{}}} | _rest], rest)

      assert {background, moved?} in [{true, true}, {false, false}]
      background
    end

    test "has the last word, and without it the tool has" do
      for {tool, own, expected} <- [
            {"lint", [], false},
            {"lint", [background: true], true},
            {"lint", [background: false], false},
            {"tests", [], true},
            {"tests", [background: nil], true},
            {"tests", [background: true], true},
            {"tests", [background: false], false}
          ] do
        assert in_background([{First, propose([call(tool, %{}, own)])}]) == expected
      end
    end

    test "is changed by a plugin before it is written, and checked as it is then" do
      for callback <- [:prepare_entry, :revise_entry],
          {tool, choice, expected} <- [
            {"lint", true, true},
            {"tests", false, false},
            # Back to what the tool says.
            {"tests", nil, true}
          ] do
        test = self()
        change = fn _session, entry -> put_in(entry.data.background, choice) end

        look = fn _session, entry ->
          send(test, entry.data.background)
          :ok
        end

        assert in_background([
                 {First, [{callback, change}] ++ propose([call(tool)])},
                 {Second, check(look)}
               ]) == expected

        assert_received ^expected
      end
    end

    test "is asked for by a plugin that has added something to it" do
      add = fn
        _session, %{type: :call_requested} = entry ->
          {put_in(entry.data.background, true), [custom("asked", nil)]}

        _session, entry ->
          entry
      end

      plugins = [{First, [prepare_entry: add] ++ propose([call("lint")])}]
      assert {:write, draft} = next(state(plugins))

      assert [
               {{"main", 2}, :call_requested, _data},
               {{"main", 3}, :call_deferred, _moved},
               {{"main", 4}, :custom_recorded, %{beside: {"main", 2}}}
             ] = written(draft)
    end

    test "can be denied" do
      deny = fn _session, %{data: data} ->
        if data.background, do: {:deny, :not_in_the_background}, else: :ok
      end

      script = check(deny) ++ propose([call("lint", %{}, background: true), call("lint")])
      assert {:write, draft} = next(state([{First, script}]))

      assert [
               {{"main", 2}, :call_requested, %{background: true}},
               {{"main", 3}, :call_finished, %{outcome: :denied, value: :not_in_the_background}},
               {{"main", 4}, :call_requested, %{background: false}}
             ] = written(draft)
    end

    test "is in the foreground if there is no such tool" do
      assert {:write, draft} = next(state([{First, propose([call("none")])}]))

      assert [
               {{"main", 2}, :call_requested, %{background: false}},
               {{"main", 3}, :call_finished, %{outcome: :denied}}
             ] =
               written(draft)
    end

    test "is dropped, or breaks the plugin, if that is neither true nor false" do
      wrong = propose_first([put_in(call("lint").data.background, :yes)])
      assert {:write, draft} = next(state([{First, wrong}, {Second, lint()}]))
      assert [{:invalid_proposal, First, :malformed, _entry}] = draft.notices
      assert [{{"main", 2}, :call_requested, %{source: Second}}] = written(draft)

      change = [prepare_entry: fn _session, entry -> put_in(entry.data.background, :yes) end]
      assert {{:crash, crash}, %{entries: []}} = next(state([{First, change ++ lint()}]))
      assert %PluginCrash{plugin: First, reason: {:invalid_answer, _entry}} = crash
    end

    defp lint, do: propose([call("lint")])
  end

  describe "a plugin that breaks" do
    test "keeps the others from saying what to do next" do
      for answer <- [fn _session -> raise "oops" end, fn _session -> {:ok, :lint} end] do
        plugins = [{First, step(answer)}, {Second, propose([call("lint")])}]
        assert {{:crash, crash}, %{entries: []}} = next(state(plugins))
        assert %PluginCrash{plugin: First, about: nil} = crash
      end
    end

    test "says which kind of entry it was, and for a call the tool" do
      break = [check_entry: fn _session, _entry -> raise "oops" end]
      state = state([{First, break}], [call("lint")])

      for {entry, about} <- [
            {@input, :input_received},
            {call("deploy"), {:call_requested, "deploy"}},
            {Entry.call_finished({"main", 2}, :ok, nil), {:call_finished, "lint"}}
          ] do
        assert {{:crash, %PluginCrash{about: ^about}}, _draft} = take(state, entry)
      end
    end

    test "is not asked any more once it is skipped" do
      oops = fn _session, _entry -> raise "oops" end

      apply = fn
        session, %{type: :run_started} -> session
        _session, _entry -> raise "oops"
      end

      break = [check_entry: oops, apply_entry: apply] ++ propose_first([call("deploy")])
      state = state([{Watcher, break}, {Second, propose([call("lint")])}])
      crash = %PluginCrash{plugin: Watcher, callback: :check_entry, reason: :oops}

      assert {:write, draft} = next(State.skip(state, crash))
      assert [{{"main", 2}, :call_requested, %{source: Second}}] = written(draft)
      assert draft.notices == []
    end
  end
end
