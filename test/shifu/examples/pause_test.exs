defmodule Shifu.Examples.PauseTest do
  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.Pause

  setup context do
    test = self()

    run = fn _args, context ->
      send(test, {:asked, context.call_id, self()})

      receive do
        {:answer, tools} -> {:ok, %{text: "", tools: tools}}
      end
    end

    toolbox = %{
      "model" => [run: run],
      "search" => [run: fn _args, _context -> {:ok, []} end]
    }

    %{session: start(context, plugins: [Pause, DefaultLoop], toolbox: toolbox)}
  end

  test "holds new calls until it is resumed, also after a restart",
       %{session: session} = context do
    :ok = send_and_wait(session, "m1", "go")
    assert_receive {:asked, {"main", 3}, model}
    :ok = Shifu.append(session, "a1", Entry.custom_recorded("paused", nil))

    # What was asked for before goes on.
    send(model, {:answer, [%{name: "search", args: %{}}]})
    held = fn -> match?(%{held: [%{reason: :paused}]}, Shifu.status(session)) end
    await(held)
    crash(context)
    await(held)

    :ok = Shifu.append(session, "a2", Entry.custom_recorded("resumed", nil))
    assert_receive {:asked, {"main", 9}, model}
    send(model, {:answer, []})
    await(fn -> List.last(types(context)) == :run_finished end)
  end

  test "can be stopped while it is paused", %{session: session} = context do
    :ok = Shifu.append(session, "a1", Entry.custom_recorded("paused", nil))
    :ok = send_and_wait(session, "m1", "go")
    :ok = Shifu.stop(session, "s1", :run)
    await(fn -> List.last(types(context)) == :run_finished end)
    refute_received {:asked, _id, _pid}
  end
end
