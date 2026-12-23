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
    def before_append(_session, _entry), do: {:deny, :closed}
  end

  defmodule Counter do
    use Shifu.Plugin

    def init_session(session, opts), do: %{session | assigns: %{count: opts[:from]}}
    def apply_entry(session, _entry), do: update_in(session.assigns.count, &(&1 + 1))
    def next_step(session), do: {:wait, session.assigns.count}
  end

  defmodule ByHand do
    @behaviour Shifu.Plugin

    @impl Shifu.Plugin
    def init_session(session, _opts), do: session

    @impl Shifu.Plugin
    def next_step(_session), do: :pass

    @impl Shifu.Plugin
    def before_append(_session, entry), do: {:ok, entry}

    @impl Shifu.Plugin
    def apply_entry(session, _entry), do: session
  end

  setup do
    %{session: Session.new("s_1"), entry: Entry.input_received("m1", "hi")}
  end

  test "an empty plugin changes nothing and lets everything pass", context do
    %{session: session, entry: entry} = context

    assert Empty.init_session(session, []) == session
    assert Empty.next_step(session) == :pass
    assert Empty.before_append(session, entry) == {:ok, entry}
    assert Empty.apply_entry(session, entry) == session
  end

  test "optional callbacks are not filled in" do
    refute function_exported?(Empty, :child_specs, 2)
    refute function_exported?(Empty, :executors, 1)
  end

  test "a plugin's own callbacks replace the defaults", context do
    %{session: session, entry: entry} = context

    assert Gate.before_append(session, entry) == {:deny, :closed}
    assert Gate.next_step(session) == :pass

    counted =
      session
      |> Counter.init_session(from: 1)
      |> Counter.apply_entry(entry)

    assert Counter.next_step(counted) == {:wait, 2}
  end

  test "only a plugin that kept the default is known to let everything pass" do
    refute Plugin.checks_entries?(Empty)
    refute Plugin.checks_entries?(Counter)
    assert Plugin.checks_entries?(Gate)
    assert Plugin.checks_entries?(ByHand)
  end

  test "a plugin that doesn't exist is an error" do
    assert_raise ArgumentError, fn -> Plugin.checks_entries?(Shifu.NoSuchPlugin) end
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
      foreground = %Call{executor: "lint"}
      background = %Call{executor: "tests", mode: :background}
      finished = %Call{executor: "edit_file", outcome: :ok}
      session = %{session | calls: %{2 => foreground, 3 => background, 4 => finished}}

      assert Plugin.running?(session, "lint")
      assert Plugin.running?(session, "tests")
      refute Plugin.running?(session, "edit_file")

      assert Plugin.busy?(session)
      refute Plugin.busy?(%{session | calls: %{3 => background, 4 => finished}})
    end
  end

  describe "proposals" do
    test "for calls" do
      assert Plugin.call("lint") == Entry.call_requested("lint", %{})

      assert Plugin.call("post", %{text: "hi"}, source: {3, 1}, wake: false) ==
               Entry.call_requested("post", %{text: "hi"}, source: {3, 1}, wake: false)

      assert Plugin.stop_call(4) == Entry.stop_requested(4)
      assert Plugin.defer(4) == Entry.call_deferred(4, nil)
      assert Plugin.defer(4, %{note: "n"}) == Entry.call_deferred(4, nil, %{note: "n"})
    end

    test "a plugin can only stop a single call" do
      assert_raise FunctionClauseError, fn -> Enum.map([:run], &Plugin.stop_call/1) end
    end

    test "for everything else" do
      assert Plugin.input("hi") == Entry.input_received(nil, "hi")
      assert Plugin.run_finished() == Entry.run_finished(:done)
      assert Plugin.run_finished(:gave_up) == Entry.run_finished(:gave_up)
      assert Plugin.custom("paused", nil) == Entry.custom("paused", nil)

      assert Plugin.custom("paused", 1, version: 2, entry_id: "x") ==
               Entry.custom("paused", 1, version: 2)
    end
  end
end
