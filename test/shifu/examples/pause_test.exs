defmodule Shifu.Examples.PauseTest do
  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.Pause
  alias Shifu.Tool

  setup context do
    test = self()

    run = fn _args, context ->
      send(test, {:asked, context.call_id, self()})

      receive do
        {:answer, tools} -> {:ok, %{text: "", tools: tools}}
      end
    end

    executors = %{
      "model" => {Tool, run: run},
      "search" => {Tool, run: fn _args, _context -> {:ok, []} end}
    }

    %{agent: start(context, plugins: [Pause, DefaultLoop], executors: executors)}
  end

  test "holds new calls until it is resumed, also after a restart", %{agent: agent} = context do
    :ok = Shifu.send_input(agent, "m1", "go")
    assert_receive {:asked, 2, model}
    :ok = Shifu.append(agent, "a1", Entry.custom("paused", nil))

    # What was asked for before goes on.
    send(model, {:answer, [%{name: "search", args: %{}}]})
    held = fn -> match?(%{held: [%{reason: :paused}]}, Shifu.status(agent)) end
    await(held)
    crash(context)
    await(held)

    :ok = Shifu.append(agent, "a2", Entry.custom("resumed", nil))
    assert_receive {:asked, 8, model}
    send(model, {:answer, []})
    await(fn -> List.last(types(context)) == :run_finished end)
  end

  test "can be stopped while it is paused", %{agent: agent} = context do
    :ok = Shifu.append(agent, "a1", Entry.custom("paused", nil))
    :ok = Shifu.send_input(agent, "m1", "go")
    :ok = Shifu.stop(agent, "s1", :run)
    await(fn -> List.last(types(context)) == :run_finished end)
    refute_received {:asked, _id, _pid}
  end
end
