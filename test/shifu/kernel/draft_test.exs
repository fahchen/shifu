defmodule Shifu.Kernel.DraftTest do
  use ExUnit.Case, async: true

  import Shifu.Plugin, only: [assign: 3]

  alias Shifu.Entry
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.State
  alias Shifu.PluginCrash
  alias Shifu.Session
  alias Shifu.SetupHelper

  defmodule Counter do
    use Shifu.Scripted, only: [:apply_entry]
  end

  defmodule Watcher do
    use Shifu.Scripted, only: [:apply_entry]
  end

  @at ~U[2026-12-23 12:30:00Z]
  @input Entry.input_received("m1", "hi")
  @lint Entry.call_requested("lint", %{})

  defp draft(plugins) do
    {:ok, setup} = SetupHelper.new(id: "s_1", plugins: plugins, tools: %{})
    Draft.new(setup.state, @at, &Callback.call/4)
  end

  defp count(session, _entry),
    do: assign(session, :count, Map.get(session.assigns, :count, 0) + 1)

  defp oops(_session, _entry), do: raise("oops")
  defp not_a_session(_session, _entry), do: :oops

  test "starts from the initial state of the plugins" do
    draft = draft([{Counter, from: 1}])

    assert %Draft{entries: [], requests: %{}, notices: [], state: %State{skipped: skipped}} =
             draft

    assert skipped == %{}
    assert draft.state.session.private == %{Counter => %{script: [from: 1]}}
  end

  test "entries get the next positions and are applied one by one" do
    draft = draft([{Counter, apply_entry: &count/2}])

    assert {:ok, draft} = Draft.put(draft, @input)
    assert {:ok, draft} = Draft.put(draft, %{@lint | line: "2", number: 9})

    assert [
             %Entry{line: "main", number: 1, written_at: @at},
             %Entry{line: "main", number: 2, written_at: @at}
           ] = Draft.entries(draft)

    assert Draft.next_position(draft) == {"main", 3}
    assert draft.state.session.assigns.count == 2
  end

  test "keeps the Session of each request until the call is finished" do
    {:ok, draft} = Draft.put(draft([{Counter, apply_entry: &count/2}]), @lint)
    {:ok, draft} = Draft.put(draft, @lint)

    assert %{
             {"main", 1} => %Session{number: 1, assigns: %{count: 1}},
             {"main", 2} => %Session{number: 2}
           } = draft.requests

    {:ok, draft} = Draft.put(draft, Entry.call_finished({"main", 1}, :ok, nil))
    assert Map.keys(draft.requests) == [{"main", 2}]
  end

  test "a crash keeps an entry out" do
    draft = draft([{Counter, apply_entry: &oops/2}])

    assert {:crash, %PluginCrash{plugin: Counter} = crash, crashed} = Draft.put(draft, @input)
    assert crashed.notices == [plugin_crashed: crash]
    assert Draft.drop(crashed, draft.state).state == draft.state
  end

  test "a plugin that is skipped doesn't see an entry" do
    draft = draft([{Watcher, apply_entry: &not_a_session/2}])

    assert {:crash, %PluginCrash{reason: {:not_a_session, :oops}} = crash, _draft} =
             Draft.put(draft, @input)

    skipped = Draft.new(State.skip(draft.state, crash), draft.written_at, &Callback.call/4)
    assert {:ok, %Draft{notices: []}} = Draft.put(skipped, @input)
  end

  test "entries that are on the Tape keep their positions and times" do
    entries =
      for number <- 1..2,
          do: Entry.put_position(@input, {"main", number}, ~U[2020-01-01 00:00:00Z])

    assert {:ok, caught_up} = Draft.catch_up(draft([]), entries)
    assert Draft.entries(caught_up) == entries

    draft = draft([{Counter, apply_entry: &oops/2}])
    assert {:crash, %PluginCrash{}, %Draft{notices: [_only_one]}} = Draft.catch_up(draft, entries)
  end
end
