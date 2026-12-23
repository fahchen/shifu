defmodule Shifu.Kernel.DraftTest do
  use ExUnit.Case, async: true

  import Shifu.Plugin, only: [assign: 3]

  alias Shifu.Entry
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.State
  alias Shifu.PluginCrash
  alias Shifu.Session

  defmodule Counter do
    use Shifu.Scripted, only: [:apply_entry]
  end

  defmodule Watcher do
    use Shifu.Scripted, only: [:apply_entry]
  end

  defmodule NoStart do
    use Shifu.Plugin

    def init_session(_session, _opts), do: raise("oops")
  end

  @at ~U[2026-12-23 12:30:00Z]
  @input Entry.input_received("m1", "hi")
  @lint Entry.call_requested("lint", %{})

  defp draft(plugins) do
    {:ok, config} = Config.new(plugins)
    {:ok, state} = State.new(config, "s_1")
    Draft.new(state, @at)
  end

  defp count(session, _entry),
    do: assign(session, :count, Map.get(session.assigns, :count, 0) + 1)

  defp oops(_session, _entry), do: raise("oops")
  defp not_a_session(_session, _entry), do: :oops

  test "starts from the initial state of the plugins" do
    draft = draft([{Counter, from: 1}])

    assert %Draft{entries: [], requests: %{}, notices: [], state: %State{broken: broken}} = draft
    assert broken == %{}
    assert draft.state.session.private == %{Counter => %{script: [from: 1]}}
  end

  test "a plugin that can't be initialized keeps the Session from starting" do
    {:ok, config} = Config.new([Counter, NoStart])

    assert {:error, %PluginCrash{plugin: NoStart, callback: :init_session}} =
             State.new(config, "s")
  end

  test "entries get the next positions and are applied one by one" do
    draft = draft([{Counter, apply_entry: &count/2}])

    assert {:ok, draft} = Draft.put(draft, @input)
    assert {:ok, draft} = Draft.put(draft, %{@lint | position: 9})

    assert [%Entry{position: 1, at: @at}, %Entry{position: 2, at: @at}] = Draft.entries(draft)
    assert Draft.next_position(draft) == 3
    assert draft.state.session.assigns.count == 2
  end

  test "keeps the Session of each request until the call is finished" do
    {:ok, draft} = Draft.put(draft([{Counter, apply_entry: &count/2}]), @lint)
    {:ok, draft} = Draft.put(draft, @lint)

    assert %{1 => %Session{position: 1, assigns: %{count: 1}}, 2 => %Session{position: 2}} =
             draft.requests

    draft = Draft.force(draft, Entry.call_finished(1, :ok, nil))
    assert Map.keys(draft.requests) == [2]
  end

  test "a crash keeps an entry out, but not one that is forced" do
    draft = draft([{Counter, apply_entry: &oops/2}])

    assert {:crash, %PluginCrash{plugin: Counter} = crash, crashed} = Draft.put(draft, @input)
    assert crashed.notices == [plugin_crashed: crash]
    assert Draft.drop(crashed, draft.state).state == draft.state

    forced = Draft.force(draft, @input)
    assert [%Entry{position: 1}] = Draft.entries(forced)
    assert %PluginCrash{plugin: Counter} = State.blocked(forced.state)
    assert [plugin_crashed: _crash] = forced.notices

    # A broken plugin isn't called again.
    assert Draft.force(forced, @input).notices == forced.notices
  end

  test "a plugin that may be skipped is, and stays so if the group is dropped" do
    draft = draft([{Watcher, on_crash: :skip, apply_entry: &not_a_session/2}])

    assert {:ok, skipped} = Draft.put(draft, @input)
    assert [plugin_crashed: %PluginCrash{reason: {:not_a_session, :oops}}] = skipped.notices
    assert State.blocked(skipped.state) == nil
    assert State.plugins(skipped.state) == []

    dropped = Draft.drop(skipped, draft.state)
    assert dropped.state.session == draft.state.session
    assert Map.keys(dropped.state.broken) == [Watcher]
    assert dropped.notices == skipped.notices
  end

  test "a plugin that may be skipped can't write assigns" do
    draft = draft([{Watcher, on_crash: :skip, apply_entry: &count/2}])

    assert {:ok, skipped} = Draft.put(draft, @input)

    assert [plugin_crashed: %PluginCrash{reason: :skippable_plugin_wrote_assigns}] =
             skipped.notices

    assert skipped.state.session.assigns == %{}
  end

  test "an entry that is on the Tape keeps its position and time" do
    entry = Entry.put_position(@input, 1, ~U[2020-01-01 00:00:00Z])
    replayed = Draft.replay(draft([]), entry)
    assert Draft.entries(replayed) == [entry]
  end
end
