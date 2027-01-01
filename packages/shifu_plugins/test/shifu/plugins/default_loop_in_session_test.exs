defmodule Shifu.Plugins.DefaultLoopInSessionTest do
  @moduledoc "What the loop tells the model in a Session that runs."

  use Shifu.SessionCase, async: true

  alias Shifu.Plugins.DefaultLoop

  defp waits(test) do
    fn _args, context ->
      send(test, {:running, context.call_id, self()})
      receive do: ({:done, value} -> {:ok, value})
    end
  end

  defp say(context, session, id, text) do
    :ok = send_and_wait(session, id, text)
    await_idle(context)
  end

  test "the model hears once that its call is in the background", context do
    test = self()

    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      send(test, {:asked, messages})
      asks? = match?([_input], messages)
      tools = if asks?, do: [%{name: "deploy", args: %{}}], else: []
      {:ok, %{text: if(asks?, do: nil, else: "ok"), tools: tools}}
    end

    toolbox = %{"deploy" => [run: waits(test), background: true], "model" => [run: model]}
    session = start(context, toolbox: toolbox, plugins: [DefaultLoop])
    :ok = send_and_wait(session, "m1", "deploy it")
    assert_receive {:running, id, task}
    assert_receive {:asked, [_input]}
    assert_receive {:asked, told}
    await_idle(context)

    assert Shifu.foreground(session, id) == :ok
    assert Shifu.background(session, id) == :ok
    await_idle(context)
    refute_received {:asked, _messages}
    assert length(Shifu.status(session).assigns.messages) == length(told) + 1

    # That is news.
    assert Shifu.foreground(session, id) == :ok
    assert Shifu.background(session, id, %{note: "halfway"}) == :ok
    assert_receive {:asked, _messages}
    await_idle(context)

    send(task, {:done, "up"})
    assert_receive {:asked, messages}
    assert %{content: {:ok, "up"}} = List.last(messages)
    await_idle(context)
  end

  test "a rewind to before a summary has the messages as they were", context do
    model = fn _args, _context -> {:ok, %{text: "ok"}} end
    session = start(context, plugins: [DefaultLoop], toolbox: %{"model" => [run: model]})
    :ok = say(context, session, "m1", "one")
    :ok = say(context, session, "m2", "two")
    position = Shifu.status(session).position
    messages = Shifu.status(session).assigns.messages
    :ok = Shifu.append(session, "c1", DefaultLoop.compacted(position, "both"))
    assert [%{summary: true} | _rest] = Shifu.status(session).assigns.messages

    :ok = Shifu.rewind(session, "r1", position)
    await(fn -> Shifu.status(session).assigns[:messages] == messages end)
  end
end
