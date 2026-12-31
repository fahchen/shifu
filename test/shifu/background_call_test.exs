defmodule Shifu.BackgroundCallTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Caller
  alias Shifu.DefaultLoop
  alias Shifu.Entry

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
    assert_receive {:running, ^id, pid}, 2_000
    pid
  end

  defp entry({line, number}) do
    assert_receive {:shifu, _id, {:entry, %Entry{line: ^line, number: ^number} = entry}}, 2_000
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
    session = start(context, plugins: [DefaultLoop], toolbox: toolbox)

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
        plugins: [{Shell, run: waits()}, DefaultLoop],
        toolbox: %{"model" => [run: ask]}
      )

    assert send_and_wait(session, "m1", "start the server") == :ok
    server = running({"main", 6})

    # The model goes on at once, and hears of the server later.
    assert_receive {:asked, [{:running, nil}]}, 2_000
    send(running({"main", 12}), {:return, {:ok, "a.ex"}})
    assert_receive {:asked, [{:running, nil}, {:ok, "a.ex"}]}, 2_000
    await_idle(context)

    send(server, {:return, {:error, "port taken"}})
    assert_receive {:asked, [{:running, nil}, {:ok, "a.ex"}, {:error, "port taken"}]}, 2_000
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
