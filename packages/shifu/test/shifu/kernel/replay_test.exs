defmodule Shifu.Kernel.ReplayTest do
  use ExUnit.Case, async: true

  import Shifu.Plugin, only: [assign: 3]

  alias Shifu.Entry
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Replay
  alias Shifu.PluginCrash
  alias Shifu.SetupHelper

  @moduletag :capture_log

  defmodule First do
    use Shifu.Scripted, only: [:apply_entry]
  end

  defmodule Second do
    use Shifu.Scripted, only: [:apply_entry]
  end

  setup do
    %{supervisor: start_supervised!(Task.Supervisor)}
  end

  defp state(plugins) do
    {:ok, setup} = SetupHelper.new(id: "s_1", plugins: plugins, tools: %{})
    setup.state
  end

  defp steps do
    for {entry, number} <- [
          {Entry.input_received("m1", "hi"), 1},
          {Entry.call_requested("lint", %{}), 2}
        ],
        do: Entry.put_position(entry, {"main", number}, ~U[2026-12-23 12:30:00Z])
  end

  # What a GenServer does with its messages.
  defp await(replay) do
    message =
      receive do
        {:"$gen_cast", message} -> message
        message -> message
      after
        5_000 -> flunk("no news of the replay #{inspect(replay)}")
      end

    case Replay.news(replay, message) do
      {:goes_on, replay} -> await(replay)
      news -> news
    end
  end

  defp count(session, _entry),
    do: assign(session, :count, Map.get(session.assigns, :count, 0) + 1)

  defp lint?(entry), do: entry.type == :call_requested

  test "applies all of it, and keeps the Session of what is open", %{supervisor: supervisor} do
    ignored = fn session, _entry ->
      true = Callback.inside?()
      %{session | number: 7}
    end

    state = state([{First, apply_entry: &count/2}, {Second, apply_entry: ignored}])

    assert {:done, draft} = supervisor |> Replay.start(state, steps()) |> await()
    assert %{number: 2, assigns: %{count: 2}} = draft.state.session
    assert %{{"main", 2} => %{assigns: %{count: 2}}} = draft.requests
    # It is written, and what a plugin does with it has been told before.
    assert %Draft{entries: [], notices: []} = draft
    refute_received _anything
  end

  test "needs no task if there is no plugin to ask" do
    assert %Draft{entries: [], state: %{session: %{number: 2}}} =
             Replay.without_plugins(state([]), steps())
  end

  test "names the plugin that breaks, hangs or takes the task down", %{supervisor: supervisor} do
    for {code, timeout, reason} <- [
          {fn -> raise("oops") end, :infinity, %RuntimeError{message: "oops"}},
          {fn -> Process.sleep(:infinity) end, 20, :timeout},
          {fn -> Process.exit(self(), :kill) end, 5_000, {:exit, :killed}}
        ] do
      breaks = fn session, entry -> if lint?(entry), do: code.(), else: session end

      state =
        state([
          {First, apply_entry: &count/2},
          {Second, as: :bad, apply_entry: breaks, timeout: timeout}
        ])

      replay = Replay.start(supervisor, state, steps())
      assert {:crash, %PluginCrash{} = crash} = await(replay)

      assert %{crash | stacktrace: []} == %PluginCrash{
               plugin: {Second, :bad},
               callback: :apply_entry,
               about: {:call_requested, "lint"},
               reason: reason
             }

      refute Process.alive?(replay.task.pid)
      refute_received _anything
    end
  end

  test "blames nobody if the supervisor of the tasks ends", %{supervisor: supervisor} do
    hangs = fn _session, _entry -> Process.sleep(:infinity) end
    replay = Replay.start(supervisor, state([{First, apply_entry: hangs}]), steps())
    id = replay.id
    assert_receive {:"$gen_cast", {Replay, ^id, _at} = message}
    # One that has been killed before it got to a plugin, or was gone before it was monitored.
    ref = replay.task.ref
    assert Replay.news(replay, {:DOWN, ref, :process, self(), :killed}) == :ended
    assert Replay.news(replay, {:DOWN, ref, :process, self(), :noproc}) == :ended

    assert {:goes_on, replay} = Replay.news(replay, message)
    :ok = stop_supervised(Task.Supervisor)
    assert await(replay) == :ended
  end

  test "can be killed, and hears nothing of another one", %{supervisor: supervisor} do
    hangs = fn _session, _entry -> Process.sleep(:infinity) end
    replay = Replay.start(supervisor, state([{First, apply_entry: hangs}]), steps())
    assert_receive {:"$gen_cast", message}
    assert Replay.kill(replay) == :ok
    refute Process.alive?(replay.task.pid)
    refute_received _anything

    another = Replay.start(supervisor, state([]), [])
    assert Replay.news(another, message) == :none
    assert {:done, _draft} = await(another)
  end

  test "is a mistake in the kernel if it breaks without a plugin", %{supervisor: supervisor} do
    replay = Replay.start(supervisor, state([]), [:not_a_step])
    assert {:shifu_kernel, {:function_clause, _stacktrace}} = catch_exit(await(replay))
  end
end
