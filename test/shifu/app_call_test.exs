defmodule Shifu.AppCallTest do
  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.Approval
  alias Shifu.FaultyTape

  defmodule Gate do
    use Shifu.Scripted
  end

  defmodule Stubborn do
    use Shifu.Plugin

    # Never ends a Run.
    def propose(_session), do: {:wait, :nothing}
  end

  @string %{type: "string"}
  @to_env %{type: "object", required: ["env"], properties: %{env: @string}}

  # Tells the test each time it runs.
  defp deploy(test \\ self()) do
    run = fn args, context ->
      send(test, {:deployed, context.call_id, args})
      {:ok, "done"}
    end

    [input_schema: @to_env, run: run]
  end

  # Runs until it is stopped.
  defp hangs(test \\ self()) do
    fn _args, context ->
      send(test, {:running, context.call_id})
      Process.sleep(:infinity)
    end
  end

  defp model(test \\ self()) do
    fn _args, context ->
      send(test, {:asked, context.session.assigns.messages})
      {:ok, %{text: "ok", tools: []}}
    end
  end

  defp open(context, plugins, toolbox \\ %{}) do
    toolbox = Map.merge(%{"deploy" => deploy(), "model" => [run: model()]}, toolbox)
    agent = start(context, plugins: plugins, toolbox: toolbox)
    :ok = Shifu.subscribe(agent)
    agent
  end

  defp ended, do: assert_receive({:shifu, _id, {:entry, %Entry{type: :run_finished}}}, 2_000)

  describe "a call of the application" do
    test "is on the Tape, runs, and the model learns of it", context do
      agent = open(context, [DefaultLoop])

      assert Shifu.call(agent, "deploy", %{env: "prod"}, id: "d_1", meta: %{user: "U7"}) == :ok
      assert_receive {:deployed, 1, %{"env" => "prod"}}
      assert_receive {:shifu, _id, {:entry, %Entry{type: :call_finished, data: finished}}}
      assert %{call_id: 1, outcome: :ok, value: "done"} = finished

      assert_receive {:asked, [message]}
      assert %{role: :tool, name: "deploy", source: {:app, "d_1"}} = message
      assert message.content == {:ok, "done"}
      ended()

      assert %{data: data} = hd(entries(context))

      assert data == %{
               tool: "deploy",
               args: %{"env" => "prod"},
               background: false,
               source: {:app, "d_1"},
               meta: %{user: "U7"}
             }
    end

    test "doesn't wake the model if it says so", context do
      agent = open(context, [DefaultLoop])

      assert Shifu.call(agent, "deploy", %{env: "a"}, id: 1, meta: %{wake: false}) == :ok
      ended()
      assert types(context) == [:call_requested, :call_finished, :run_finished]
      refute_received {:asked, _messages}
    end

    test "joins the open Run, and a stop ends it", context do
      agent = open(context, [Stubborn], %{"tests" => [run: hangs()]})
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert Shifu.call(agent, "tests", %{}, id: "t_1") == :ok
      assert_receive {:running, 2}
      assert %{run: %{started_at: 1}} = Shifu.status(agent)

      assert Shifu.stop(agent, "s1", :run) == :ok
      ended()
      assert %{type: :call_finished, data: %{outcome: :cancelled}} = Enum.at(entries(context), 3)
    end

    test "needs an ID, and no other options than there are", context do
      agent = open(context, [])

      for opts <- [[], [id: nil]] do
        assert_raise ArgumentError, ~r/needs an :id/, fn ->
          Shifu.call(agent, "deploy", %{env: "prod"}, opts)
        end
      end

      assert_raise ArgumentError, ~r/unknown keys \[:wake\]/, fn ->
        Shifu.call(agent, "deploy", %{env: "prod"}, id: 1, wake: false)
      end

      assert_raise ArgumentError, ~r/:background has to be true or false, got: "yes"/, fn ->
        Shifu.call(agent, "deploy", %{env: "prod"}, id: 1, background: "yes")
      end

      assert entries(context) == []
    end
  end

  describe "sending it again" do
    test "doesn't run it twice, whatever is in it, also after a restart", context do
      agent = open(context, [DefaultLoop])
      assert Shifu.call(agent, "deploy", %{env: "prod"}, id: "d_1") == :ok
      # While it runs, or right after that.
      assert Shifu.call(agent, "deploy", %{env: "prod"}, id: "d_1") == :ok
      ended()

      crash(context)
      await(fn -> Shifu.call(agent, "deploy", %{env: "test"}, id: "d_1") == :ok end)
      # The same ID of something else is another one.
      assert Shifu.send_input(agent, "d_1", "hi") == :ok

      sent = for %{data: %{source: {:app, id}}} <- entries(context), do: id
      assert sent == ["d_1"]
      assert_received {:deployed, 1, _args}
      refute_received {:deployed, _call_id, _args}
    end

    test "is what to do if the answer got lost", context do
      agent = open(context, [Stubborn])
      FaultyTape.break(context.faults, :append, :lost_answer)

      assert {:error, _reason} = Shifu.call(agent, "deploy", %{env: "prod"}, id: "d_1")
      await(fn -> Shifu.call(agent, "deploy", %{env: "prod"}, id: "d_1") == :ok end)

      # It was written. As nobody can tell whether it had started, it doesn't now.
      await(fn -> length(entries(context)) == 2 end)
      assert [%{type: :call_requested}, %{data: %{outcome: :unknown}}] = entries(context)
    end
  end

  describe "a plugin" do
    test "can have it wait, until it is sent again", context do
      agent = open(context, [Approval, DefaultLoop])
      send_it = fn -> Shifu.call(agent, "deploy", %{env: "prod"}, id: "d_1") end

      for _time <- 1..2, do: assert(send_it.() == {:error, {:held, :needs_approval}})
      assert entries(context) == []
      assert %{held: [], run: nil} = Shifu.status(agent)

      decision = %{source: {:app, "d_1"}, args: %{"env" => "prod"}}
      assert Shifu.append(agent, "a_1", Entry.custom("approved", decision)) == :ok
      # Nobody kept it.
      refute_receive {:deployed, _call_id, _args}, 20

      # That was for something else.
      assert Shifu.call(agent, "deploy", %{env: "test"}, id: "d_1") ==
               {:error, {:held, :needs_approval}}

      assert send_it.() == :ok
      assert_receive {:deployed, 2, %{"env" => "prod"}}
    end

    test "can deny it, and nothing is written", context do
      deny = fn _session, entry ->
        if entry.type == :call_requested, do: {:deny, "no"}, else: :ok
      end

      agent = open(context, [{Gate, check_entry: deny}])

      assert Shifu.call(agent, "deploy", %{env: "prod"}, id: "d_1") == {:rejected, "no"}
      assert entries(context) == []
    end

    test "that breaks on it keeps it from starting", context do
      agent = open(context, [{Gate, prepare_entry: fn _session, _entry -> raise "oops" end}])

      assert {:error, %Shifu.PluginCrash{plugin: Gate}} =
               Shifu.call(agent, "deploy", %{env: "prod"}, id: "d_1")

      assert entries(context) == []
    end
  end

  test "a mistake is told right away, and not written", context do
    agent = open(context, [])
    assert Shifu.call(agent, "depoly", %{}, id: 1) == {:rejected, :not_registered}
    assert {:rejected, {:invalid_args, _errors}} = Shifu.call(agent, "deploy", %{}, id: 1)
    assert entries(context) == []
  end

  test "it can't start in a Run that is being stopped, but in the next one", context do
    agent = open(context, [])
    pid = branch(context)
    assert Shifu.send_input(agent, "m1", "hi") == :ok

    # Both are there before the agent gets to end the Run.
    :ok = :sys.suspend(pid)
    stop = queued(pid, 1, fn -> Shifu.stop(agent, "s1", :run) end)
    send_it = fn -> Shifu.call(agent, "deploy", %{env: "prod"}, id: "d_1") end
    call = queued(pid, 2, send_it)
    :ok = :sys.resume(pid)

    assert Task.await(stop) == :ok
    assert Task.await(call) == {:error, :stopping}
    ended()

    assert send_it.() == :ok
    assert_receive {:deployed, 4, %{"env" => "prod"}}
  end

  defp queued(pid, count, fun) do
    task = Task.async(fun)
    await(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, count} end)
    task
  end
end
