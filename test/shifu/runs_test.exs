defmodule Shifu.RunsTest do
  @moduledoc "When Runs start and end, and when a line is idle."

  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Plugin
  alias Shifu.Toolbox

  defmodule Loop do
    use Shifu.Scripted, only: [:propose]
  end

  # Waits until the test lets it go on, and says that it runs.
  defp hangs do
    test = self()

    fn _args, context ->
      send(test, {:running, context.call_id, self()})
      receive(do: ({:return, result} -> result))
    end
  end

  # What each request to the model sees, and its answers one after the other.
  defp model(answers) do
    test = self()
    answers = start_supervised!({Agent, fn -> answers end}, id: make_ref())

    run = fn _args, context ->
      send(test, {:asked, length(context.session.assigns.messages)})
      Agent.get_and_update(answers, &{hd(&1), tl(&1)})
    end

    [run: run, output_schema: DefaultLoop.answer_schema()]
  end

  defp says(text), do: {:ok, %{text: text}}
  defp asks_for(name), do: {:ok, %{tools: [%{name: name, args: %{}}]}}

  defp idle, do: assert_receive({:shifu, _id, {:notice, {:idle, "main"}}}, 2_000)
  defp no_notice, do: refute_received({:shifu, _id, {:notice, {:idle, _line}}})

  # The Runs on the main line: what each was for, whether the line was idle before, and how
  # it ended.
  defp runs(context) do
    ends =
      for %{type: :run_finished, data: data} <- entries(context), into: %{}, do: {data.run, data}

    for %{type: :run_started, data: data} = entry <- entries(context) do
      ended = ends[Entry.position(entry)]
      {data.kind, data.fresh, ended && {ended.status, ended.reason}}
    end
  end

  @done {:completed, nil}

  test "a tool takes two Runs, and the line is idle once, after both", context do
    toolbox = %{"model" => model([asks_for("read"), says("done")])}
    toolbox = Map.put(toolbox, "read", run: fn _args, _context -> {:ok, "text"} end)
    session = start(context, plugins: [DefaultLoop], toolbox: toolbox)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "read it")
    idle()
    assert runs(context) == [{:model, true, @done}, {:model, false, @done}]

    assert types(context) == [
             :run_started,
             :input_received,
             :call_requested,
             :call_finished,
             :call_requested,
             :call_finished,
             :run_finished,
             :run_started,
             :call_requested,
             :call_finished,
             :run_finished
           ]

    # What opens no Run changes nothing.
    :ok = Shifu.append(session, "a1", Entry.custom_recorded("note", nil))
    _state = rest(context)
    no_notice()
    assert length(runs(context)) == 2
  end

  test "a call of the application has a Run of its own, which doesn't ask the model", context do
    toolbox = %{"model" => model([says("done")])}
    toolbox = Map.put(toolbox, "sync", run: fn _args, _context -> {:ok, "synced"} end)
    session = start(context, plugins: [DefaultLoop], toolbox: toolbox)
    :ok = Shifu.subscribe(session)
    assert push_and_wait(session, {:call, "sync", %{}}, id: "c1") == :ok
    idle()
    assert runs(context) == [{:call, true, @done}]
    refute_received {:asked, _count}

    # The model sees it with the next request.
    :ok = send_and_wait(session, "m1", "and?")
    assert_receive {:asked, 2}
    idle()
    assert runs(context) == [{:call, true, @done}, {:model, true, @done}]
  end

  test "a call in the background doesn't keep the line from being idle", context do
    toolbox = %{"serve" => [run: hangs(), background: true]}
    session = start(context, toolbox: toolbox)
    :ok = Shifu.subscribe(session)
    assert push_and_wait(session, {:call, "serve", %{}}, id: "c1") == :ok
    assert_receive {:running, id, _worker}
    idle()
    assert runs(context) == [{:call, true, @done}]
    assert %{run: nil, calls: %{^id => _call}} = Shifu.status(session)
  end

  test "an input that comes while the model is asked is for the next Run", context do
    toolbox = %{"model" => [run: hangs()]}
    session = start(context, plugins: [DefaultLoop], toolbox: toolbox)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:running, _id, first}
    :ok = send_and_wait(session, "m2", "and?")
    # A stop is only of this Run.
    assert Shifu.stop(session, "s1", :run) == :ok
    assert_receive {:running, _id, second}
    refute Process.alive?(first)
    no_notice()
    send(second, {:return, says("done")})
    idle()
    assert runs(context) == [{:model, true, {:cancelled, :stopped}}, {:model, false, @done}]
  end

  test "a request that fails ends the Run, and the line is idle", context do
    toolbox = %{"model" => model([{:error, {:no_retry, :down}}, says("done")])}
    session = start(context, plugins: [DefaultLoop], toolbox: toolbox)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")
    idle()
    failed = {:failed, {:model_failed, {:no_retry, :down}}}
    assert runs(context) == [{:model, true, failed}]

    :ok = Shifu.append(session, "r1", DefaultLoop.retry_model())
    idle()
    assert runs(context) == [{:model, true, failed}, {:model, true, @done}]
  end

  # Fails as soon as the call named "a" runs.
  defp failing(context) do
    propose = fn
      %{run: nil} -> :pass
      %{calls: calls} when calls == %{} -> {:ok, [Plugin.call("a"), Plugin.call("b")]}
      %{assigns: %{give_up: true}} -> {:fail, :no_use}
      _session -> {:wait, :word}
    end

    toolbox = %{"a" => [run: hangs()], "b" => [run: hangs(), background: true]}
    session = start(context, plugins: [{Loop, propose: propose}], toolbox: toolbox)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "go")
    for _call <- 1..2, do: assert_receive({:running, _id, _worker})
    session
  end

  test "a Run that fails ends what goes on in it, but nothing in the background", context do
    session = failing(context)
    :ok = Shifu.assign(session, :give_up, true)
    idle()
    assert runs(context) == [{:model, true, {:failed, :no_use}}]
    # Nobody has asked for a stop.
    assert Enum.take(types(context), -2) == [:call_finished, :run_finished]
    assert [%{outcome: :cancelled}] = finished(context)
    assert [%{tool: "b", stopping: false}] = Map.values(Shifu.status(session).calls)
  end

  test "a stop while a Run fails cancels it", context do
    session = failing(context)
    # So the call doesn't end yet.
    toolbox = plugin(context, Toolbox)
    :ok = :sys.suspend(toolbox)
    :ok = Shifu.assign(session, :give_up, true)
    await(fn -> match?(%{run: %{stopping: true}}, Shifu.status(session)) end)
    refute :stop_requested in types(context)
    assert Shifu.stop(session, "s1", :run) == :ok
    :ok = :sys.resume(toolbox)
    idle()
    assert runs(context) == [{:model, true, {:cancelled, :stopped}}]
  end

  test "a Run fails also if the Tape has to be read again meanwhile", context do
    session = failing(context)
    toolbox = plugin(context, Toolbox)
    :ok = :sys.suspend(toolbox)
    :ok = Shifu.assign(session, :give_up, true)
    await(fn -> match?(%{run: %{stopping: true}}, Shifu.status(session)) end)
    # The first is the one of `outdate/1`, and the next that of the end of the call.
    :ok = reread_line(context)
    assert %{run: %{stopping: true}} = Shifu.status(session)
    :ok = :sys.resume(toolbox)
    idle()
    assert runs(context) == [{:model, true, {:failed, :no_use}}]
  end

  # As `reread/1`, which asks the process of each plugin.
  defp reread_line(context) do
    test = self()

    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, :read)
      :ok
    end)

    :ok = outdate(context)
    assert_receive :read
    await(fn -> Shifu.Kernel.Runtime.current?(:sys.get_state(thread(context)).runtime) end)
    :ok
  end

  test "Runs that open for nothing come to an end", context do
    propose = fn session -> if session.run, do: :pass, else: :run end
    session = start(context, plugins: [{Loop, propose: propose}], max_proposals: 10)
    await_idle(context)
    assert %{wait: {:too_many_steps, 10}, run: nil} = Shifu.status(session)
    assert length(entries(context)) == 10
  end

  test "what was left to do after a Run is done after a restart", context do
    toolbox = %{"model" => model([asks_for("read"), says("done")])}
    toolbox = Map.put(toolbox, "read", run: fn _args, _context -> {:ok, "text"} end)
    opts = [plugins: [DefaultLoop], toolbox: toolbox]
    session = start(context, opts)

    # The first is the input, then the request and the answer, the call and its result.
    FaultyTape.after_group(context.faults, 6, fn -> die(:session) end)
    :ok = send_and_wait(session, "m1", "read it")
    await(fn -> thread(context) == nil end)
    assert List.last(types(context)) == :run_finished

    start_again(context, opts)
    await(fn -> length(runs(context)) == 2 end)
    await_idle(context)
    # It was idle for nobody but the new process.
    assert [{:model, true, @done}, {:model, _fresh, @done}] = runs(context)
  end

  defp finished(context),
    do: for(%{type: :call_finished, data: data} <- entries(context), do: data)
end
