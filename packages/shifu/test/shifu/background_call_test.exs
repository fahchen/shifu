defmodule Shifu.BackgroundCallTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.SmallLoop

  defmodule Gate do
    use Shifu.Scripted, only: [:check_entry]
  end

  # As the documentation of `Shifu.Tool` shows it.
  defmodule Shell do
    use Shifu.Plugin

    @schema %{
      type: "object",
      properties: %{command: %{type: "string"}, background: %{type: "boolean"}},
      required: ["command"]
    }

    @impl Shifu.Plugin
    def init(_thread, opts),
      do: %{tools: [%Shifu.Tool{name: "bash", input_schema: @schema, run: opts[:run]}]}

    @impl Shifu.Plugin
    def prepare_entry(_session, %{data: %{tool: "bash", args: %{"background" => choice}}} = entry)
        when is_boolean(choice),
        do: put_in(entry.data.background, choice)
  end

  # Tells the test when it runs, and waits for what to return.
  defp waits(test \\ self()) do
    fn _args, context ->
      send(test, {:running, context.call_id, self()})
      receive do: ({:return, result} -> result)
    end
  end

  defp running(id) do
    assert_receive {:running, ^id, pid}
    pid
  end

  defp entry({line, number}) do
    assert_receive {:shifu, _id, {:entry, %Entry{line: ^line, number: ^number} = entry}}
    entry
  end

  # The plugin makes these calls of "server", which waits.
  defp run(context, calls, server) do
    calls = Enum.map(calls, &{"server", %{}, &1})
    toolbox = %{"server" => [run: waits()] ++ server}
    session = start(context, plugins: [{Caller, calls: calls}], toolbox: toolbox)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "go")
    session
  end

  defp background(context) do
    {pid, _monitor} = :sys.get_state(thread(context)).runtime.background
    pid
  end

  defp new_background(context, old) do
    await(fn ->
      case :sys.get_state(thread(context)).runtime.background do
        {pid, _monitor} when pid != old -> pid
        _not_yet -> false
      end
    end)
  end

  test "a line always has one background Run, without entries of its own", context do
    session = start(context)
    pid = background(context)
    workers = Names.via({:workers, context.id})
    assert Task.Supervisor.children(workers) == [pid]
    assert entries(context) == []

    :ok = send_and_wait(session, "m1", "hi")
    await_idle(context)
    assert background(context) == pid
    assert types(context) == [:run_started, :input_received, :run_finished]
  end

  for reason <- [:kill, :shutdown] do
    test "a background Run that ends with #{reason} ends only its calls", context do
      session = run(context, [[background: true], [background: false]], [])
      background_id = {"main", 4}
      foreground_id = {"main", 6}
      worker = running(background_id)
      foreground = running(foreground_id)
      {run, _monitor} = :sys.get_state(thread(context)).runtime.run
      old = background(context)

      monitor = Process.monitor(worker)
      Process.exit(old, unquote(reason))
      assert_receive {:DOWN, ^monitor, :process, ^worker, reason}
      # The latter if it is killed before it has looked at the request for the monitor.
      assert reason in [:killed, :noproc]
      await(fn -> Shifu.call_state(session, background_id) == {:ok, {:unknown, :lost}} end)
      new_background(context, old)
      assert Process.alive?(foreground)
      assert {^run, _monitor} = :sys.get_state(thread(context)).runtime.run

      send(foreground, {:return, {:ok, "done"}})
      await_idle(context)
      assert outcomes(context) == [{background_id, :unknown, :lost}, {foreground_id, :ok, "done"}]
    end
  end

  test "a call of a background Run that breaks runs again as often as its tool allows", context do
    session = run(context, [[background: true]], max_retries: 1)
    id = {"main", 4}
    first = running(id)
    old = background(context)
    Process.exit(old, :kill)
    assert_receive {:shifu, _id, {:notice, {:retrying, ^id, :run_crashed}}}
    second = running(id)
    assert second != first
    refute Process.alive?(first)
    assert Shifu.call_state(session, id) == {:ok, :running}

    Process.exit(new_background(context, old), :kill)
    await(fn -> Shifu.call_state(session, id) == {:ok, {:unknown, :lost}} end)
    await_idle(context)
    assert outcomes(context) == [{id, :unknown, :lost}]
    refute_received {:running, ^id, _pid}
  end

  test "what a call has asked for ends before that runs again with another background Run",
       context do
    test = self()

    outer = fn _args, context ->
      send(test, {:outer, self()})
      Shifu.Tool.call(context, "inner", %{})
    end

    toolbox = %{"outer" => [run: outer, max_retries: 1], "inner" => [run: waits()]}
    session = start(context, toolbox: toolbox)
    :ok = push_and_wait(session, {:call, "outer", %{}}, id: "c1", background: true)
    assert_receive {:running, first, inner}
    await_idle(context)
    Process.exit(background(context), :kill)

    assert_receive {:running, second, again}
    assert second != first
    refute Process.alive?(inner)
    send(again, {:return, {:ok, 7}})
    await(fn -> Shifu.call_state(session, {"main", 3}) == {:ok, {:ok, {:ok, 7}}} end)
    await_idle(context)
    assert [{^first, _ended, _why}, {^second, :ok, 7}, _outer] = outcomes(context)
  end

  # The plugin hears that the former Run is gone before it hears of the move.
  defp moved_too_late(context, session, id) do
    plugin = plugin(context, Shifu.Toolbox)
    old = background(context)
    :ok = :sys.suspend(plugin)
    Process.exit(old, :kill)
    new_background(context, old)
    assert Shifu.foreground(session, id) == :ok
    :ok = :sys.resume(plugin)
  end

  test "a call whose background Run breaks as it moves to the foreground is lost", context do
    session = start(context, toolbox: %{"a" => [run: waits()]})
    :ok = push_and_wait(session, {:call, "a", %{}}, id: "c1", background: true)
    running({"main", 3})
    await_idle(context)
    moved_too_late(context, session, {"main", 3})
    await(fn -> match?(%{run: nil}, Shifu.status(session)) end)
    await_idle(context)
    assert outcomes(context) == [{{"main", 3}, :unknown, :lost}]
  end

  test "such a call runs again in the foreground if its tool allows that", context do
    session = start(context, toolbox: %{"a" => [run: waits(), max_retries: 1]})
    :ok = push_and_wait(session, {:call, "a", %{}}, id: "c1", background: true)
    running({"main", 3})
    await_idle(context)
    moved_too_late(context, session, {"main", 3})
    send(running({"main", 3}), {:return, {:ok, 1}})
    await_idle(context)
    assert outcomes(context) == [{{"main", 3}, :ok, 1}]
  end

  test "a call that is stopped as its background Run breaks is cancelled", context do
    session = start(context, toolbox: %{"a" => [run: waits(), max_retries: 1]})
    :ok = push_and_wait(session, {:call, "a", %{}}, id: "c1", background: true)
    running({"main", 3})
    await_idle(context)
    plugin = plugin(context, Shifu.Toolbox)
    :ok = :sys.suspend(plugin)
    old = background(context)
    Process.exit(old, :kill)
    new_background(context, old)
    assert Shifu.stop(session, "s1", {"main", 3}) == :ok
    :ok = :sys.resume(plugin)
    await(fn -> outcomes(context) == [{{"main", 3}, :cancelled, nil}] end)
  end

  test "moving to the background transfers the monitor before the old Run breaks", context do
    session = run(context, [[background: false], [background: false]], [])
    id = {"main", 4}
    moved = running(id)
    foreground = running({"main", 5})
    plugin = plugin(context, Shifu.Toolbox)
    {old, :foreground} = :sys.get_state(plugin).owners[id]

    assert Shifu.background(session, id) == :ok

    assert {new, :background} =
             await(fn ->
               case :sys.get_state(plugin).owners[id] do
                 {_ref, :background} = owner -> owner
                 _not_yet -> false
               end
             end)

    assert new != old
    {run, _monitor} = :sys.get_state(thread(context)).runtime.run
    monitor = Process.monitor(foreground)
    Process.exit(run, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^foreground, :killed}
    await_idle(context)
    assert Process.alive?(moved)
    send(moved, {:return, {:ok, "still up"}})
    await(fn -> Shifu.call_state(session, id) == {:ok, {:ok, "still up"}} end)
  end

  test "a background result is checked again if its Run breaks while it is checked", context do
    test = self()

    check = fn
      _session, %{type: :call_finished} ->
        send(test, {:checking, self()})
        receive(do: (:go_on -> :ok))

      _session, _entry ->
        :ok
    end

    session =
      start(context, plugins: [{Gate, check_entry: check}], toolbox: %{"a" => [run: waits()]})

    :ok = push_and_wait(session, {:call, "a", %{}}, id: "c1", background: true)
    pid = running({"main", 3})
    await_idle(context)
    send(pid, {:return, {:ok, 1}})
    assert_receive {:checking, checker}
    old = background(context)
    assert %{group: %{by: {^old, _ref}}} = :sys.get_state(thread(context)).runtime

    monitor = Process.monitor(checker)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^checker, :killed}
    assert_receive {:checking, another}
    assert another != checker
    send(another, :go_on)
    await(fn -> Shifu.call_state(session, {"main", 3}) == {:ok, {:ok, 1}} end)
    assert outcomes(context) == [{{"main", 3}, :ok, 1}]
  end

  test "a crash of Workers is a crash of both Runs", context do
    _session = run(context, [[background: true], [background: false]], max_retries: 1)
    background_id = {"main", 4}
    foreground_id = {"main", 6}
    worker = running(background_id)
    old_foreground = running(foreground_id)
    old_background = background(context)

    Process.exit(Names.whereis({:workers, context.id}), :kill)
    again = running(background_id)
    foreground = running(foreground_id)
    refute Process.alive?(worker)
    refute Process.alive?(old_foreground)
    assert background(context) != old_background
    send(again, {:return, {:ok, 1}})
    send(foreground, {:return, {:ok, 2}})
    await_idle(context)
    assert Enum.sort(outcomes(context)) == [{background_id, :ok, 1}, {foreground_id, :ok, 2}]
  end

  test "one that is cut off by a hard kill is lost once, however often that happens", context do
    test = self()

    model = fn _args, context ->
      send(test, {:asked, context.session.assigns.messages})
      {:ok, %{text: "I see"}}
    end

    toolbox = %{"deploy" => [run: waits(), max_retries: 2], "model" => [run: model]}
    options = [toolbox: toolbox, plugins: [SmallLoop]]
    session = start(context, options)
    :ok = push_and_wait(session, {:call, "deploy", %{}}, id: "c1", background: true)
    id = {"main", 3}
    running(id)
    await_idle(context)

    for _restart <- 1..3 do
      supervisor = Names.whereis({:session, context.id})
      monitor = Process.monitor(supervisor)
      Process.exit(supervisor, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^supervisor, :killed}
      ^session = start_again(context, options)
      await(fn -> outcomes(context) == [{id, :unknown, :restarted}] end)
      await_idle(context)
    end

    assert Enum.count(types(context), &(&1 == :call_finished)) == 1
    refute_received {:asked, _messages}
    refute_received {:running, ^id, _pid}

    :ok = send_and_wait(session, "m1", "how is it going?")
    assert_receive {:asked, messages}
    assert inspect(messages) =~ "restarted"
  end

  test "a foreground move that was written before a Run crash is still taken over", context do
    session = run(context, [[background: true], [background: false]], [])
    id = {"main", 4}
    running(id)
    running({"main", 6})
    _state = rest(context)
    test = self()

    FaultyTape.break(context.faults, :append, :lost_answer)

    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, {:reading, self()})
      receive(do: (:go_on -> :ok))
    end)

    assert Shifu.foreground(session, id) == {:error, {:exit, :timeout}}
    assert_receive {:reading, reader}
    {run, _monitor} = :sys.get_state(thread(context)).runtime.run
    Process.exit(run, :kill)
    await(fn -> :sys.get_state(thread(context)).runtime.run == {:broken, run} end)
    send(reader, :go_on)
    await_idle(context)
    assert outcomes(context) == [{id, :unknown, :lost}, {{"main", 6}, :unknown, :lost}]
    assert :call_awaited in types(context)
  end

  test "too many background Run crashes give up the line", context do
    session = start(context)
    line = thread(context)
    {:ok, monitor} = Shifu.monitor_session(session)
    # An older crash does not count.
    :sys.replace_state(line, fn thread ->
      put_in(thread.runtime.background_crashes, [System.monotonic_time(:millisecond) - 6_000])
    end)

    for _crash <- 1..5 do
      old = background(context)
      Process.exit(old, :kill)
      new_background(context, old)
    end

    :ok = Shifu.subscribe(session)
    Process.exit(background(context), :kill)
    assert_receive {:shifu, _id, {:notice, {:session_failed, :background_run_crashed}}}
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
  end

  describe "of one tool, some calls" do
    test "are in the background and others aren't, whatever the tool says", context do
      session = run(context, [[background: true], [background: false], []], background: true)

      assert %{type: :call_requested, data: %{background: true}} = entry({"main", 4})
      assert %{type: :call_deferred, data: %{call_id: {"main", 4}}} = entry({"main", 5})
      assert %{type: :call_requested, data: %{background: false}} = entry({"main", 6})
      assert %{type: :call_requested, data: %{background: true}} = entry({"main", 7})
      assert %{type: :call_deferred, data: %{call_id: {"main", 7}}} = entry({"main", 8})
      for number <- [4, 6, 7], do: running({"main", number})

      # The Run only waits for the one in the foreground, and a stop only ends that.
      await(fn -> match?(%{wait: :calls, run: %{}}, Shifu.status(session)) end)
      assert Shifu.stop(session, "s1", :run) == :ok
      assert %{data: %{call_id: {"main", 6}, outcome: :cancelled}} = entry({"main", 10})
      assert %{type: :run_finished} = entry({"main", 11})
      assert %{run: nil, calls: calls} = Shifu.status(session)
      assert Map.keys(calls) == [{"main", 4}, {"main", 7}]
    end
  end

  describe "a call that asks for the background" do
    setup context, do: %{session: run(context, [[background: true]], [])}

    test "ends if it is stopped itself", %{session: session} do
      worker = running({"main", 4})
      monitor = Process.monitor(worker)
      assert %{type: :run_finished} = entry({"main", 6})

      assert Shifu.stop(session, "s1", {"main", 4}) == :ok
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
      assert %{data: %{call_id: {"main", 4}, outcome: :cancelled}} = entry({"main", 8})
    end

    test "goes on while the Tape is read again", %{session: session} = context do
      worker = running({"main", 4})
      assert %{type: :run_finished} = entry({"main", 6})

      reread(context)
      :ok = Shifu.subscribe(session, %{"main" => 5})
      send(worker, {:return, {:ok, "up"}})
      assert %{data: %{call_id: {"main", 4}, outcome: :ok, value: "up"}} = entry({"main", 7})
    end

    test "is lost if the Session is closed", context do
      running({"main", 4})
      assert %{type: :run_finished} = entry({"main", 6})

      :ok = Shifu.close_session(context.id)
      start_again(context, plugins: [{Caller, calls: []}], toolbox: %{"server" => [run: waits()]})
      await(fn -> length(entries(context)) == 7 end)

      assert [%{data: %{call_id: {"main", 4}, outcome: :unknown, value: :restarted}}, closed] =
               Enum.take(entries(context), -2)

      assert closed.type == :session_closed

      refute_received {:running, _id, _pid}
    end
  end

  test "it has no more time than the tool allows", context do
    run(context, [[background: true]], timeout: 20)
    running({"main", 4})
    assert %{type: :run_finished} = entry({"main", 6})
    assert %{data: %{call_id: {"main", 4}, outcome: :error, value: :timeout}} = entry({"main", 7})
  end

  test "the application starts one, and the Run doesn't wait for it", context do
    toolbox = %{"server" => [run: waits()]}
    session = start(context, plugins: [{Caller, calls: []}], toolbox: toolbox)
    :ok = Shifu.subscribe(session)

    assert push_and_wait(session, {:call, "server", %{}}, id: "c1", background: true) == :ok
    worker = running({"main", 3})
    assert %{type: :run_finished} = entry({"main", 5})
    # The second one isn't written, whatever it says.
    assert push_and_wait(session, {:call, "server", %{}}, id: "c1", background: false) == :ok
    assert Shifu.stop(session, "s1", :run) == :ok

    send(worker, {:return, {:ok, "up"}})
    assert %{data: %{call_id: {"main", 3}, outcome: :ok, value: "up"}} = entry({"main", 7})
  end

  test "the model isn't asked about one that says so", context do
    toolbox = %{"server" => [run: fn _args, _context -> {:ok, "up"} end]}
    toolbox = Map.put(toolbox, "model", run: fn _args, _context -> {:ok, %{text: "hm"}} end)
    session = start(context, plugins: [SmallLoop], toolbox: toolbox)

    opts = [id: "c1", background: true, meta: %{wake: false}]
    assert push_and_wait(session, {:call, "server", %{}}, opts) == :ok
    await(fn -> length(entries(context)) == 5 end)
    assert %{run: nil, calls: calls} = rest(context) && Shifu.status(session)
    assert calls == %{}

    assert Enum.sort(types(context)) ==
             [:call_deferred, :call_finished, :call_requested, :run_finished, :run_started]
  end

  test "the model chooses with an argument that the plugin of the tool goes by", context do
    test = self()

    ask = fn _args, context ->
      messages = context.session.assigns.messages
      send(test, {:asked, for(%{role: :tool, content: content} <- messages, do: content)})

      case Enum.count(messages, &(&1.role == :assistant)) do
        0 -> {:ok, %{tools: [%{name: "bash", args: %{command: "serve", background: true}}]}}
        1 -> {:ok, %{tools: [%{name: "bash", args: %{command: "ls"}}]}}
        _later -> {:ok, %{text: "It is up."}}
      end
    end

    session =
      start(context,
        plugins: [{Shell, run: waits()}, SmallLoop],
        toolbox: %{"model" => [run: ask]}
      )

    assert send_and_wait(session, "m1", "start the server") == :ok
    server = running({"main", 6})

    # The model goes on at once, and hears of the server later.
    assert_receive {:asked, [{:running, nil}]}
    send(running({"main", 12}), {:return, {:ok, "a.ex"}})
    assert_receive {:asked, [{:running, nil}, {:ok, "a.ex"}]}
    await_idle(context)

    send(server, {:return, {:error, "port taken"}})
    assert_receive {:asked, [{:running, nil}, {:ok, "a.ex"}, {:error, "port taken"}]}
  end

  # What the request and the tool say was for the start.
  test "one that was moved is still in the background once the Tape is read again", context do
    tool = [run: waits(), background: true]
    session = run(context, [[background: false]], tool)
    worker = running({"main", 4})
    assert Shifu.background(session, {"main", 4}) == :ok
    assert %{type: :run_finished} = entry({"main", 6})

    reread(context)
    :ok = Shifu.subscribe(session, %{"main" => 5})
    assert %{run: nil, calls: %{{"main", 4} => %{mode: :background}}} = Shifu.status(session)

    send(worker, {:return, {:ok, "up"}})
    assert %{data: %{call_id: {"main", 4}, outcome: :ok, value: "up"}} = entry({"main", 7})
  end
end
