defmodule Shifu.AppCallTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.SmallLoop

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
    session = start(context, plugins: plugins, toolbox: toolbox)
    :ok = Shifu.subscribe(session)
    session
  end

  defp ended, do: assert_receive({:shifu, _id, {:entry, %Entry{type: :run_finished}}})

  describe "a call of the application" do
    test "is on the Tape, runs, and the model learns of it", context do
      session = open(context, [SmallLoop])

      assert push_and_wait(session, {:call, "deploy", %{env: "prod"}},
               id: "d_1",
               meta: %{user: "U7", wake: true}
             ) == :ok

      assert_receive {:deployed, {"main", 3}, %{"env" => "prod"}}
      assert_receive {:shifu, _id, {:entry, %Entry{type: :call_finished, data: finished}}}
      assert %{call_id: {"main", 3}, outcome: :ok, value: "done"} = finished

      assert_receive {:asked, [message]}
      assert %{role: :tool, name: "deploy", source: {:app, "d_1"}} = message
      assert message.content == {:ok, "done"}
      ended()

      assert %{data: data} = Enum.at(entries(context), 1)

      assert data == %{
               tool: "deploy",
               args: %{"env" => "prod"},
               background: false,
               source: {:app, "d_1"},
               meta: %{user: "U7", wake: true}
             }
    end

    test "doesn't wake the model if it says so", context do
      session = open(context, [SmallLoop])

      assert push_and_wait(session, {:call, "deploy", %{env: "a"}}, id: 1, meta: %{wake: false}) ==
               :ok

      ended()
      assert types(context) == [:run_started, :call_requested, :call_finished, :run_finished]
      refute_received {:asked, _messages}
    end

    test "joins the open Run, and a stop ends it", context do
      session = open(context, [Stubborn, Shifu.StaysOpen], %{"tests" => [run: hangs()]})
      assert send_and_wait(session, "m1", "hi") == :ok
      assert push_and_wait(session, {:call, "tests", %{}}, id: "t_1") == :ok
      assert_receive {:running, {"main", 4}}
      assert %{run: %{id: {"main", 2}}} = Shifu.status(session)

      assert Shifu.stop(session, "s1", :run) == :ok
      ended()
      assert %{type: :call_finished, data: %{outcome: :cancelled}} = Enum.at(entries(context), 4)
    end

    test "takes no other options than there are", context do
      session = open(context, [])

      assert_raise ArgumentError, ~r/unknown or repeated options \[:wake\]/, fn ->
        push_and_wait(session, {:call, "deploy", %{env: "prod"}}, id: 1, wake: false)
      end

      assert_raise ArgumentError,
                   ~r/value for :background option: expected one of \[nil, true, false\]$/,
                   fn ->
                     push_and_wait(session, {:call, "deploy", %{env: "prod"}},
                       id: 1,
                       background: "yes"
                     )
                   end

      assert entries(context) == []
    end
  end

  describe "sending it again" do
    test "doesn't run it twice, whatever is in it, also after a restart", context do
      session = open(context, [SmallLoop])
      assert push_and_wait(session, {:call, "deploy", %{env: "prod"}}, id: "d_1") == :ok
      # While it runs, or right after that.
      assert push_and_wait(session, {:call, "deploy", %{env: "prod"}}, id: "d_1") == :ok
      ended()

      crash(context)
      await(fn -> push_and_wait(session, {:call, "deploy", %{env: "test"}}, id: "d_1") == :ok end)
      # The same ID of something else is another one.
      assert send_and_wait(session, "d_1", "hi") == :ok

      sent = for %{data: %{source: {:app, id}}} <- entries(context), do: id
      assert sent == ["d_1"]
      assert_received {:deployed, {"main", 3}, _args}
      refute_received {:deployed, _call_id, _args}
    end

    test "is what to do if the answer got lost", context do
      session = open(context, [Stubborn])
      FaultyTape.break(context.faults, :append, :lost_answer)

      assert {:error, _reason} =
               push_and_wait(session, {:call, "deploy", %{env: "prod"}}, id: "d_1")

      await(fn -> push_and_wait(session, {:call, "deploy", %{env: "prod"}}, id: "d_1") == :ok end)

      # It was written, and runs once the line has found that out.
      await(fn -> length(entries(context)) == 3 end)
      assert [_run, %{type: :call_requested}, %{data: %{outcome: :ok}}] = entries(context)
      assert_received {:deployed, {"main", 3}, _args}
      refute_received {:deployed, _call_id, _args}
    end
  end

  describe "a plugin" do
    test "can have it wait, until it is sent again", context do
      check = fn
        session, %{type: :call_requested, data: %{tool: "deploy", args: args}} ->
          if session.assigns[:approved] == args, do: :ok, else: {:hold, :needs_approval}

        _session, _entry ->
          :ok
      end

      session = open(context, [{Gate, check_entry: check}, SmallLoop])
      send_it = fn -> push_and_wait(session, {:call, "deploy", %{env: "prod"}}, id: "d_1") end

      for _time <- 1..2, do: assert(send_it.() == {:error, {:held, :needs_approval}})
      assert entries(context) == []
      assert %{held: [], run: nil} = Shifu.status(session)

      assert Shifu.assign(session, :approved, %{"env" => "prod"}) == :ok
      # Nobody kept it.
      refute_receive {:deployed, _call_id, _args}, 20

      # That was for something else.
      assert push_and_wait(session, {:call, "deploy", %{env: "test"}}, id: "d_1") ==
               {:error, {:held, :needs_approval}}

      assert send_it.() == :ok
      assert_receive {:deployed, {"main", 4}, %{"env" => "prod"}}
    end

    test "can deny it, and nothing is written", context do
      deny = fn _session, entry ->
        if entry.type == :call_requested, do: {:deny, "no"}, else: :ok
      end

      session = open(context, [{Gate, check_entry: deny}])

      assert push_and_wait(session, {:call, "deploy", %{env: "prod"}}, id: "d_1") ==
               {:rejected, "no"}

      assert entries(context) == []
    end

    test "that breaks on it keeps it from starting", context do
      break = fn _session, _entry -> raise "oops" end
      session = open(context, [{Gate, on_crash: :fail_run, prepare_entry: break}])

      call =
        Task.async(fn -> push_and_wait(session, {:call, "deploy", %{env: "prod"}}, id: "d_1") end)

      await(fn -> retrying?(context) end)
      more_tries(context)
      assert {:error, %Shifu.PluginCrash{plugin: Gate}} = Task.await(call)
      assert entries(context) == []
    end
  end

  test "a mistake is told right away, and not written", context do
    session = open(context, [])
    assert push_and_wait(session, {:call, "depoly", %{}}, id: 1) == {:rejected, :not_registered}

    assert {:rejected, {:invalid_args, _errors}} =
             push_and_wait(session, {:call, "deploy", %{}}, id: 1)

    assert entries(context) == []
  end

  test "it can't start in a Run that is being stopped, but in the next one", context do
    session = open(context, [Shifu.StaysOpen])
    pid = thread(context)
    assert send_and_wait(session, "m1", "hi") == :ok

    # Both are there before the thread gets to end the Run.
    _pid = suspend(context)
    stop = queued(pid, 1, fn -> Shifu.stop(session, "s1", :run) end)

    send_it = fn ->
      {:ok, ref} = Shifu.push(session, {:call, "deploy", %{env: "prod"}}, id: "d_1")
      Shifu.await_reply(ref, 3_000)
    end

    call = queued(pid, 2, send_it)
    :ok = :sys.resume(pid)

    assert Task.await(stop) == :ok
    assert Task.await(call) == :ok
    assert_receive {:deployed, {"main", 7}, %{"env" => "prod"}}
  end

  defp queued(pid, count, fun) do
    task = Task.async(fun)
    await(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, count} end)
    task
  end
end
