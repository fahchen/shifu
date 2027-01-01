defmodule Shifu.ForegroundTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Forked

  defmodule Veto do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def check_entry(_session, %{type: :call_awaited}), do: {:deny, :waiting_not_allowed}
  end

  defp waits(test) do
    fn _args, context ->
      send(test, {:running, context.call_id, self()})
      receive do: ({:done, value} -> {:ok, value})
    end
  end

  defp background_call(session, name) do
    :ok = push_and_wait(session, {:call, name, %{}}, id: name, background: true)
    assert_receive {:running, id, pid}
    {id, pid}
  end

  test "opens a call Run that waits for the deploy and queues what the user says", context do
    test = self()

    model = fn _args, context ->
      send(test, {:asked, context.session.assigns.messages})
      {:ok, %{text: "Deployed"}}
    end

    toolbox = %{"deploy" => [run: waits(test)], "model" => [run: model]}
    session = start(context, toolbox: toolbox, plugins: [DefaultLoop])
    {id, task} = background_call(session, "deploy")
    await_idle(context)
    assert Shifu.foreground(session, id) == :ok

    assert %{run: %{kind: :call}, calls: %{^id => %{mode: :foreground}}} = Shifu.status(session)
    assert worker(context, id) == task
    assert Shifu.foreground(session, id) == :ok

    {:ok, input} = Shifu.push(session, {:user, "Is it deployed?"}, id: "m1")
    await(fn -> Shifu.status(session).queue == 1 end)
    refute_received {:asked, _messages}

    send(task, {:done, "up"})
    assert Shifu.await_reply(input, 3_000) == :ok
    assert_receive {:asked, messages}
    assert Enum.any?(messages, &match?(%{role: :tool, content: {:ok, "up"}}, &1))
    assert Enum.any?(messages, &match?(%{role: :user, content: "Is it deployed?"}, &1))
    await_idle(context)

    events =
      for entry <- entries(context) do
        case entry do
          %{type: :run_started, data: %{kind: kind}} -> {:run_started, kind}
          %{type: :call_finished, data: %{call_id: ^id}} -> :deployed
          _other -> entry.type
        end
      end

    assert events == [
             {:run_started, :call},
             :call_requested,
             :call_deferred,
             :run_finished,
             {:run_started, :call},
             :call_awaited,
             :deployed,
             :run_finished,
             {:run_started, :model},
             :input_received,
             :call_requested,
             :call_finished,
             :run_finished
           ]

    before = entries(context)
    assert Shifu.foreground(session, id) == {:rejected, :not_open}
    assert entries(context) == before
  end

  test "a veto leaves the background task and does not open a Run", context do
    session = start(context, toolbox: %{"task" => [run: waits(self())]}, plugins: [Veto])
    {id, task} = background_call(session, "task")
    await_idle(context)
    before = entries(context)

    assert Shifu.foreground(session, id) == {:rejected, :waiting_not_allowed}
    assert %{run: nil, calls: %{^id => %{mode: :background}}} = Shifu.status(session)
    assert worker(context, id) == task
    assert entries(context) == before

    send(task, {:done, :ok})
    await(fn -> outcomes(context) == [{id, :ok, :ok}] end)
  end

  test "an outer call and its inner call move in both directions without restarting", context do
    test = self()

    outer = fn _args, context ->
      send(test, {:running, context.call_id, self()})
      Shifu.Tool.call(context, "inner", %{})
    end

    session = start(context, toolbox: %{"outer" => [run: outer], "inner" => [run: waits(test)]})
    {outer_id, outer_pid} = background_call(session, "outer")
    assert_receive {:running, inner_id, inner_pid}
    await_idle(context)

    assert Shifu.foreground(session, outer_id) == :ok
    assert %{run: %{kind: :call}, calls: calls} = Shifu.status(session)
    assert calls[outer_id].mode == :foreground
    assert calls[inner_id].mode == :foreground

    assert Shifu.background(session, outer_id) == :ok
    await_idle(context)
    assert %{run: nil, calls: calls} = Shifu.status(session)
    assert calls[outer_id].mode == :background
    assert calls[inner_id].mode == :background
    assert worker(context, inner_id) == inner_pid
    assert worker(context, outer_id) == outer_pid

    moves =
      for %{type: :call_awaited, data: %{call_id: id}} <- entries(context), do: id

    assert moves == [outer_id, inner_id]

    send(inner_pid, {:done, 7})
    await(fn -> outcomes(context) == [{inner_id, :ok, 7}, {outer_id, :ok, {:ok, 7}}] end)
  end

  test "only the waiting for a fork moves", context do
    session = start(context, toolbox: Forked.toolbox(self()), plugins: Forked.plugins())
    :ok = fork_and_wait(session, "wait here", id: "a")
    assert_receive {:waiting, "here", model, _context}
    await_idle(context)
    [{id, _call}] = Map.to_list(Shifu.status(session).calls)

    assert Shifu.foreground(session, id) == :ok
    assert %{run: %{kind: :call}} = Shifu.status(session)
    assert Shifu.background(session, id) == :ok
    await_idle(context)
    assert Shifu.foreground(session, id) == :ok
    assert Process.alive?(model)

    send(model, {:say, "found it"})
    await(fn -> Forked.outcome(context, "a") == {:ok, "found it"} end)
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

  test "a Run that is being stopped takes no call, and the next one does", context do
    test = self()
    toolbox = Forked.toolbox(test, %{"deploy" => [run: waits(test)]})
    session = start(context, toolbox: toolbox, plugins: Forked.plugins())
    {id, task} = background_call(session, "deploy")
    :ok = fork_and_wait(session, "wait here", id: "a", background: false)
    assert_receive {:waiting, "here", _model, _context}
    line = Forked.name(context, "a")
    fork = Shifu.thread(session, line)
    :ok = :sys.suspend(fork)

    # It waits for the fork to stop.
    assert Shifu.stop(session, "s1", :run) == :ok
    assert Shifu.foreground(session, id) == {:error, :run_stopping}
    :ok = :sys.resume(fork)
    await_idle(context)

    assert Shifu.foreground(session, id) == :ok
    send(task, {:done, "up"})
    await_idle(context)
  end

  test "a call that runs again after a restart sees the Session of its request", context do
    test = self()

    run = fn _args, %{session: session} = tool ->
      send(test, {:seen, session.assigns[:step], self()})
      receive do: ({:done, value} -> {:ok, {value, tool.call_id}})
    end

    options = [toolbox: %{"deploy" => [run: run, max_retries: 2]}, snapshot_every: 1]
    session = start(context, options)
    :ok = Shifu.assign(session, :step, 1)
    :ok = push_and_wait(session, {:call, "deploy", %{}}, id: "deploy", background: true)
    assert_receive {:seen, 1, _task}
    [{id, _call}] = Map.to_list(Shifu.status(session).calls)
    :ok = Shifu.assign(session, :step, 2)
    assert Shifu.foreground(session, id) == :ok

    supervisor = Shifu.Kernel.Names.whereis({:session, context.id})
    monitor = Process.monitor(supervisor)
    Process.exit(supervisor, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^supervisor, :killed}
    start_again(context, options)
    assert_receive {:seen, 1, task}
    send(task, {:done, "up"})
    await_idle(context)
  end
end
