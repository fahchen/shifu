defmodule Shifu.Examples.BuildsTest do
  use Shifu.SessionCase, async: true

  alias Shifu.BuildService
  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.Builds
  alias Shifu.Examples.Builds.Watcher
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names

  # Starts a build when it is asked to, and says what it was told last.
  defp model(_args, %{session: %{assigns: %{messages: messages}}} = context) do
    :ok = context.emit.("...")

    case List.last(messages) do
      %{role: :user, content: "build"} ->
        {:ok, %{text: nil, tools: [%{name: "start_build", args: %{}}]}}

      %{role: :user, content: "build " <> branch} ->
        {:ok, %{text: nil, tools: [%{name: "start_build", args: %{"branch" => branch}}]}}

      %{content: content} ->
        {:ok, %{text: inspect(content), tools: []}}
    end
  end

  setup context do
    service = start_supervised!(BuildService)

    opts = [
      plugins: [{Builds, service: {BuildService, service}}, DefaultLoop],
      toolbox: %{"model" => [run: &model/2]}
    ]

    %{session: start(context, opts), service: service, opts: opts}
  end

  # Nothing is left to do for that many inputs.
  defp idle(context, count) do
    await(fn -> Enum.count(types(context), &(&1 == :input_received)) == count end)
    await_idle(context)
  end

  defp outcome(context, tool) do
    ids =
      for %{type: :call_requested, data: %{tool: ^tool}} = e <- entries(context),
          do: Entry.position(e)

    for %{type: :call_finished, data: %{call_id: id} = data} <- entries(context),
        id in ids,
        do: {data.outcome, data.value}
  end

  defp results(context) do
    for %{type: :input_received, data: %{input_id: {:build, _build}} = data} <- entries(context),
        do: data.content
  end

  defp watcher(context) do
    [{_id, pid, _type, _modules}] =
      Supervisor.which_children(Names.via({:plugin_children, context.id, Builds}))

    pid
  end

  test "a build goes on after its call and its Run, and its result wakes the model", context do
    :ok = send_and_wait(context.session, "m1", "build main")
    idle(context, 1)
    assert outcome(context, "start_build") == [ok: %{build: 1}]
    assert BuildService.builds(context.service) == [{"main", nil}]

    # The watcher has to listen to the next thread.
    crash(context)
    :ok = send_and_wait(context.session, "m2", "build next")
    idle(context, 2)

    :ok = BuildService.finish(context.service, 2, "red")
    :ok = BuildService.finish(context.service, 1, "green")
    await(fn -> length(results(context)) == 2 end)
    assert Enum.sort(results(context)) == ["Build 1 is over: green", "Build 2 is over: red"]
  end

  test "a stop of the Run leaves a build alone that has started", context do
    :ok = send_and_wait(context.session, "m1", "build main")
    idle(context, 1)
    :ok = send_and_wait(context.session, "m2", "hello")
    :ok = Shifu.stop(context.session, "s1", :run)
    assert BuildService.builds(context.service) == [{"main", nil}]
  end

  test "nobody is needed who was there when it began", context do
    :ok = send_and_wait(context.session, "m1", "build main")
    idle(context, 1)

    # The watcher and the thread first, then everything.
    Process.exit(watcher(context), :kill)
    crash(context)
    :ok = Shifu.close_session(context.id)
    :ok = BuildService.finish(context.service, 1, "green")
    start(context, context.opts)
    idle(context, 2)

    # Told twice, written once.
    Process.exit(watcher(context), :kill)
    crash(context)
    :ok = Shifu.append(context.session, "a1", Entry.custom_recorded("later", nil))
    assert results(context) == ["Build 1 is over: green"]
  end

  test "one whose answer got lost is found again", context do
    :ok = BuildService.after_start(context.service, fn -> {:error, :no_answer} end)
    :ok = send_and_wait(context.session, "m1", "build main")
    idle(context, 1)
    assert outcome(context, "start_build") == [unknown: :no_answer]
    :ok = BuildService.finish(context.service, 1, "green")
    idle(context, 2)
    assert results(context) == ["Build 1 is over: green"]
  end

  test "one whose node went down before it was written is found again", context do
    gone? = fn -> worker(context, {"main", 6}) == nil end

    node = fn ->
      Process.exit(Names.whereis({:session, context.id}), :kill)
      await(gone?)
      {:ok, 1}
    end

    :ok = BuildService.after_start(context.service, node)
    :ok = send_and_wait(context.session, "m1", "build main")
    await(gone?)
    start_again(context, context.opts)
    idle(context, 1)
    assert {{"main", 6}, :unknown, :lost} in outcomes(context)
    :ok = BuildService.finish(context.service, 1, "green")
    idle(context, 2)
    assert results(context) == ["Build 1 is over: green"]
  end

  test "one that was stopped while it started is stopped at the service", context do
    test = self()

    :ok =
      BuildService.after_start(context.service, fn ->
        send(test, :started)
        receive(do: (:go_on -> {:ok, 1}))
      end)

    :ok = send_and_wait(context.session, "m1", "build main")
    assert_receive :started
    assert Shifu.stop(context.session, "s1", :run) == :ok
    idle(context, 1)
    assert outcome(context, "start_build") == [cancelled: nil]
    send(context.service, :go_on)
    await(fn -> BuildService.builds(context.service) == [{"main", "stopped"}] end)
    assert results(context) == []
  end

  test "one that a fork has left while it started goes on", context do
    test = self()

    :ok =
      BuildService.after_start(context.service, fn ->
        send(test, :started)
        receive(do: (:go_on -> {:ok, 1}))
      end)

    :ok = send_and_wait(context.session, "m1", "build main")
    assert_receive :started
    :ok = fork_and_wait(context.session, "hello", id: "f1")
    # The fork cancels the call, which is open where it goes on from.
    await(fn -> {:cancelled, :forked} in outcome(context, "start_build") end)

    # Had the watcher asked what to do with the build, it would wait for the answer.
    send(context.service, :go_on)
    await(fn -> {:ok, %{build: 1}} in outcome(context, "start_build") end)
    assert BuildService.builds(context.service) == [{"main", nil}]
    :ok = BuildService.finish(context.service, 1, "green")
    await(fn -> results(context) == ["Build 1 is over: green"] end)
  end

  test "one that couldn't be started is left to the model", context do
    :ok = BuildService.after_start(context.service, fn -> {:error, :refused} end)
    :ok = send_and_wait(context.session, "m1", "build main")
    idle(context, 1)
    :ok = send_and_wait(context.session, "m2", "build")
    idle(context, 2)
    assert [error: :refused, denied: {:invalid_args, _errors}] = outcome(context, "start_build")
    assert BuildService.builds(context.service) == []
  end

  test "a watcher that is there before the thread waits for it", context do
    id = context.id <> " later"
    on_exit(fn -> Shifu.close_session(id) end)
    {:ok, 1} = BuildService.start(context.service, "main", "key")
    :ok = BuildService.finish(context.service, 1, "green")

    start_supervised!(
      {Builds.Watcher, thread: Shifu.thread(id), service: {BuildService, context.service}}
    )

    started = [run: fn _args, _context -> {:ok, %{build: 1}} end]
    toolbox = %{"model" => [run: &model/2], "start_build" => started}
    session = start(%{context | id: id}, plugins: [DefaultLoop], toolbox: toolbox)
    :ok = send_and_wait(session, "m1", "build main")
    await(fn -> results(%{context | id: id}) == ["Build 1 is over: green"] end)
  end

  test "a result waits until the Tape works again", context do
    :ok = send_and_wait(context.session, "m1", "build main")
    idle(context, 1)
    for _time <- 1..2, do: FaultyTape.break(context.faults, :append, :error)
    :ok = BuildService.finish(context.service, 1, "green")
    idle(context, 2)
    assert results(context) == ["Build 1 is over: green"]
  end

  # That of the Session mostly ends with the thread, before it hears of that.
  test "a watcher follows the thread again after that broke", context do
    opts = [thread: Shifu.thread(context.id), service: {BuildService, context.service}]
    watcher = start_supervised!({Watcher, opts})
    followed = fn -> :sys.get_state(watcher).monitor end
    before = await(followed)
    Process.exit(thread(context), :kill)
    await(fn -> followed.() != before end)
  end

  test "a watcher that can't pass on a result crashes, and the next one does", context do
    :ok = send_and_wait(context.session, "m1", "build main")
    idle(context, 1)
    :ok = BuildService.finish(context.service, 1, "green")
    idle(context, 2)
    watcher = watcher(context)
    monitor = Process.monitor(watcher)
    FaultyTape.break(context.faults, :append, :error)
    send(watcher, {:again, 7, "red", 8})
    assert_receive {:DOWN, ^monitor, :process, ^watcher, {:not_written, 7, :broken}}
    await(fn -> Shifu.status(context.session).plugins[Builds] == :running end)
    await(fn -> watcher(context) not in [watcher, :restarting] end)
  end
end
