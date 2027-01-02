defmodule Shifu.PluginTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Plugin
  alias Shifu.Session
  alias Shifu.Session.Call

  defmodule Empty do
    use Shifu.Plugin
  end

  defmodule Gate do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def check_entry(_session, _entry), do: {:deny, :closed}
  end

  defmodule Counter do
    use Shifu.Plugin

    def init(_thread, opts), do: %{private: %{count: opts[:from]}}
    def apply_entry(session, _entry), do: update_in(session.private.count, &(&1 + 1))
    def propose(session), do: {:wait, session.private.count}
  end

  # None of these knows every entry.
  defmodule Picky do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def prepare_entry(_session, %{type: :run_finished} = entry), do: {entry, [custom("a", nil)]}

    @impl Shifu.Plugin
    def check_entry(session, %{type: :run_finished}) when session.run == nil, do: {:deny, :no_run}

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :run_finished}), do: assign(session, :done, true)
  end

  defmodule Reviser do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def revise_entry(_session, %{type: :run_finished} = entry),
      do: put_in(entry.data.reason, :revised)
  end

  setup do
    %{session: Session.new("s_1"), entry: Entry.input_received("m1", "hi")}
  end

  test "a plugin has only the callbacks it defines", context do
    %{session: session, entry: entry} = context

    has = fn plugin ->
      for {name, arity} <- Plugin.callbacks(), function_exported?(plugin, name, arity), do: name
    end

    assert Enum.map([Empty, Gate, Counter], has) == [
             [],
             [:check_entry],
             [:init, :propose, :apply_entry]
           ]

    assert Gate.check_entry(session, entry) == {:deny, :closed}
    %{private: private} = Counter.init(Shifu.thread("s_1"), from: 1)
    counted = Counter.apply_entry(%{session | private: private}, entry)
    assert Counter.propose(counted) == {:wait, 2}
  end

  test "a misspelled callback is no plugin's, and @impl true says so" do
    code = """
    defmodule Shifu.PluginTest.Misspelled#{System.unique_integer([:positive])} do
      use Shifu.Plugin

      @impl true
      def chek_entry(_session, _entry), do: {:deny, :closed}
    end
    """

    {_modules, [warning]} = Code.with_diagnostics(fn -> Code.compile_string(code) end)
    assert warning.message =~ "chek_entry/2"
    assert warning.message =~ "@impl"
  end

  test "a process of a plugin has a name that only depends on the Session" do
    name = fn id -> id |> Shifu.thread() |> Plugin.name(:jobs) end
    start = {Agent, :start_link, [fn -> :here end, [name: name.("s_1")]]}
    start_supervised!(%{id: :jobs, start: start})
    assert Agent.get(name.("s_1"), & &1) == :here
    assert GenServer.whereis(name.("s_2")) == nil
  end

  test "what no clause is for stays as it is, passes and changes nothing", context do
    %{session: session, entry: entry} = context
    finished = Entry.run_finished({"main", 1}, :completed)

    assert {^finished, [_added]} = Picky.prepare_entry(session, finished)
    assert Picky.check_entry(session, finished) == {:deny, :no_run}
    assert Picky.apply_entry(session, finished).assigns == %{done: true}

    assert Picky.prepare_entry(session, entry) == entry
    assert Picky.check_entry(session, entry) == :ok
    assert Picky.apply_entry(session, entry) == session
  end

  test "an entry that a plugin has nothing to revise in stays as it is", context do
    %{session: session, entry: entry} = context

    assert Reviser.revise_entry(session, Entry.run_finished({"main", 1}, :completed)) ==
             Entry.run_finished({"main", 1}, :completed, :revised)

    assert Reviser.revise_entry(session, entry) == entry
  end

  test "clauses for everything, functions in between and no @impl are no reason to warn" do
    for {name, impl} <- [{"WithImpl", "@impl Shifu.Plugin"}, {"WithoutImpl", ""}] do
      code = """
      defmodule Shifu.PluginTest.#{name}#{System.unique_integer([:positive])} do
        use Shifu.Plugin

        #{impl}
        def prepare_entry(_session, %{type: :custom_recorded} = entry), do: {entry, []}
        def prepare_entry(_session, entry), do: entry

        def helper, do: :ok

        #{impl}
        def revise_entry(_session, entry), do: entry

        #{impl}
        def check_entry(_session, _entry), do: {:deny, :closed}

        #{impl}
        def apply_entry(session, %{type: :custom_recorded}), do: session
      end
      """

      {[{module, _binary}], warnings} = Code.with_diagnostics(fn -> Code.compile_string(code) end)
      assert warnings == []
      assert module.check_entry(nil, nil) == {:deny, :closed}
      assert module.apply_entry(:session, nil) == :session
      refute function_exported?(module, :propose, 1)
    end
  end

  describe "state" do
    test "goes to assigns or private", %{session: session} do
      session =
        session
        |> Plugin.assign(:lint, :stale)
        |> Plugin.put_private(:dirty, true)

      assert session.assigns == %{lint: :stale}
      assert session.private == %{dirty: true}
    end

    test "says what is still running", %{session: session} do
      foreground = %Call{tool: "lint"}
      background = %Call{tool: "tests", mode: :background}
      finished = %Call{tool: "edit_file", outcome: :ok}

      session = %{
        session
        | calls: %{{"main", 2} => foreground, {"main", 3} => background, {"main", 4} => finished}
      }

      assert Plugin.running?(session, "lint")
      assert Plugin.running?(session, "tests")
      refute Plugin.running?(session, "edit_file")

      assert Plugin.busy?(session)

      refute Plugin.busy?(%{
               session
               | calls: %{{"main", 3} => background, {"main", 4} => finished}
             })
    end
  end

  test "which of two positions is later goes by the path, not by the number", context do
    # A fork that goes on from the fourth entry of the main line.
    session = %{context.session | line: "7", number: 3, path: [{"7", 1, 3}, {"main", 1, 4}]}

    assert Plugin.later?(session, {"7", 3}, {"7", 2})
    assert Plugin.later?(session, {"7", 1}, {"main", 4})
    refute Plugin.later?(session, {"main", 4}, {"7", 1})
    refute Plugin.later?(session, {"7", 1}, {"7", 1})

    # What isn't on the path comes before all that is, as an empty start does.
    refute Plugin.later?(session, {"main", 5}, {"main", 1})
    assert Plugin.later?(session, {"main", 1}, {"main", 0})
  end

  describe "proposals" do
    test "for calls" do
      assert Plugin.call("lint") == Entry.call_requested("lint", %{})

      assert Plugin.call("post", %{text: "hi"}, source: {{"main", 3}, 1}, wake: false) ==
               Entry.call_requested("post", %{text: "hi"}, source: {{"main", 3}, 1}, wake: false)

      id = {"main", 4}
      assert Plugin.stop_call(id) == Entry.stop_requested(id)
      assert Plugin.stop_call(id, %{why: "slow"}) == Entry.stop_requested(id, nil, %{why: "slow"})
      assert Plugin.defer(id) == Entry.call_deferred(id)
      assert Plugin.defer(id, %{note: "n"}) == Entry.call_deferred(id, %{note: "n"})
    end

    test "a plugin can only stop a single call" do
      assert_raise FunctionClauseError, fn -> Enum.map([:run], &Plugin.stop_call/1) end
    end

    test "for everything else" do
      assert Plugin.input("hi") == Entry.input_received(nil, "hi", source: nil)

      assert Plugin.input("hi", meta: %{from: 3}) ==
               Entry.input_received(nil, "hi", source: nil, meta: %{from: 3})

      assert Plugin.custom("a", 1, meta: %{b: 2}) == Entry.custom_recorded("a", 1, meta: %{b: 2})
      assert Plugin.custom("paused", nil) == Entry.custom_recorded("paused", nil)

      assert Plugin.custom("paused", 1, version: 2) ==
               Entry.custom_recorded("paused", 1, version: 2)
    end
  end

  test "says what may be written after use Shifu.Plugin" do
    for {opts, said} <- [
          {"on_crash: :stop",
           ~r/value for :on_crash option: expected one of \[:skip, :fail_run\]$/},
          {"on_crsh: :skip", ~r/unknown or repeated options \[:on_crsh\]/},
          {":skip", ~r/have to be a keyword list/}
        ] do
      code = "defmodule Shifu.PluginTest.Wrong do\n  use Shifu.Plugin, #{opts}\nend"
      assert_raise ArgumentError, said, fn -> Code.eval_string(code) end
    end
  end
end
