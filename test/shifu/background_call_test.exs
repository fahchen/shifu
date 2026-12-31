defmodule Shifu.BackgroundCallTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Caller
  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.FaultyTape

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

  defp entry(position) do
    assert_receive {:shifu, _id, {:entry, %Entry{position: ^position} = entry}}, 2_000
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

      assert %{type: :call_requested, data: %{background: true}} = entry(3)
      assert %{type: :call_deferred, data: %{call_id: 3}} = entry(4)
      assert %{type: :call_requested, data: %{background: false}} = entry(5)
      assert %{type: :call_requested, data: %{background: true}} = entry(6)
      assert %{type: :call_deferred, data: %{call_id: 6}} = entry(7)
      for id <- [3, 5, 6], do: running(id)

      # The Run only waits for the one in the foreground, and a stop only ends that.
      await(fn -> match?(%{wait: :calls, run: %{}}, Shifu.status(session)) end)
      assert Shifu.stop(session, "s1", :run) == :ok
      assert %{data: %{call_id: 5, outcome: :cancelled}} = entry(9)
      assert %{type: :run_finished} = entry(10)
      assert %{run: nil, calls: calls} = Shifu.status(session)
      assert Map.keys(calls) == [3, 6]
    end
  end

  describe "a call that asks for the background" do
    setup context, do: %{session: run(context, [[background: true]], [])}

    test "ends if it is stopped itself", %{session: session} do
      worker = running(3)
      monitor = Process.monitor(worker)
      assert %{type: :run_finished} = entry(5)

      assert Shifu.stop(session, "s1", 3) == :ok
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
      assert %{data: %{call_id: 3, outcome: :cancelled}} = entry(7)
    end

    test "goes on if the agent crashes", %{session: session} = context do
      worker = running(3)
      assert %{type: :run_finished} = entry(5)

      crash(context)
      :ok = Shifu.subscribe(session, 6)
      send(worker, {:return, {:ok, "up"}})
      assert %{data: %{call_id: 3, outcome: :ok, value: "up"}} = entry(6)
    end

    test "is lost if the Session is closed", context do
      running(3)
      assert %{type: :run_finished} = entry(5)

      :ok = Shifu.close_session(context.id)
      start_again(context, plugins: [{Caller, calls: []}], toolbox: %{"server" => [run: waits()]})
      await(fn -> length(entries(context)) == 5 end)
      assert %{data: %{call_id: 3, outcome: :unknown, value: :lost}} = List.last(entries(context))
      refute_received {:running, _id, _pid}
    end
  end

  test "it has no more time than the tool allows", context do
    run(context, [[background: true]], timeout: 20)
    running(3)
    assert %{type: :run_finished} = entry(5)
    assert %{data: %{call_id: 3, outcome: :error, value: :timeout}} = entry(6)
  end

  test "the application starts one, and the Run doesn't wait for it", context do
    toolbox = %{"server" => [run: waits()]}
    session = start(context, plugins: [{Caller, calls: []}], toolbox: toolbox)
    :ok = Shifu.subscribe(session)

    assert Shifu.call(session, "server", %{}, id: "c1", background: true) == :ok
    worker = running(2)
    assert %{type: :run_finished} = entry(4)
    # The second one isn't written, whatever it says.
    assert Shifu.call(session, "server", %{}, id: "c1", background: false) == :ok
    assert Shifu.stop(session, "s1", :run) == :ok

    send(worker, {:return, {:ok, "up"}})
    assert %{data: %{call_id: 2, outcome: :ok, value: "up"}} = entry(6)
  end

  test "the model isn't asked about one that says so", context do
    toolbox = %{"server" => [run: fn _args, _context -> {:ok, "up"} end]}
    toolbox = Map.put(toolbox, "model", run: fn _args, _context -> {:ok, %{text: "hm"}} end)
    session = start(context, plugins: [DefaultLoop], toolbox: toolbox)

    opts = [id: "c1", background: true, meta: %{wake: false}]
    assert Shifu.call(session, "server", %{}, opts) == :ok
    await(fn -> length(entries(context)) == 4 end)
    assert %{run: nil, calls: calls} = rest(context) && Shifu.status(session)
    assert calls == %{}

    assert Enum.sort(types(context)) ==
             [:call_deferred, :call_finished, :call_requested, :run_finished]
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
    server = running(5)

    # The model goes on at once, and hears of the server later.
    assert_receive {:asked, [{:running, nil}]}, 2_000
    send(running(9), {:return, {:ok, "a.ex"}})
    assert_receive {:asked, [{:running, nil}, {:ok, "a.ex"}]}, 2_000
    await(fn -> Shifu.status(session).run == nil end)

    send(server, {:return, {:error, "port taken"}})
    assert_receive {:asked, [{:running, nil}, {:ok, "a.ex"}, {:error, "port taken"}]}, 2_000
  end

  # The key came later. Whether a call is in the background is in the entry after it.
  test "a Tape from before that goes on", context do
    at = ~U[2026-12-23 12:30:00Z]
    request = Entry.call_requested("server", %{}, source: {3, 1})
    old = %{request | data: Map.delete(request.data, :background)}

    entries =
      [Entry.input_received("m1", "go"), old, old, Entry.call_deferred(3)]
      |> Enum.with_index(1)
      |> Enum.map(fn {entry, position} -> Entry.put_position(entry, position, at) end)

    :ok = FaultyTape.append(context.id, 0, entries, elem(context.storage, 1))
    toolbox = %{"server" => [run: waits(), background: true]}
    session = start(context, plugins: [{Caller, calls: []}], toolbox: toolbox)

    await(fn -> Shifu.status(session)[:run] == nil and length(entries(context)) == 7 end)

    assert [{2, :unknown}, {3, :unknown}] =
             for(%{data: %{call_id: id, outcome: how}} <- entries(context), do: {id, how})
  end
end
