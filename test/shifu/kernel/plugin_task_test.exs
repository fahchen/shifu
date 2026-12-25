defmodule Shifu.Kernel.PluginTaskTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginTask
  alias Shifu.PluginCrash

  # Not a real plugin, but one the kernel would call the same way.
  defmodule Helper do
    def link(test) do
      pid = spawn_link(fn -> Process.sleep(:infinity) end)
      send(test, {:linked, pid})
    end
  end

  defp enter(timeout, callback \\ :map),
    do: PluginTask.enter(%PluginConfig{module: Enum, timeout: timeout}, callback)

  # What GenServer.call/3 sends.
  defp ask(request) do
    from = {self(), make_ref()}
    send(self(), {:"$gen_call", from, request})
    from
  end

  test "returns what the function does" do
    task =
      PluginTask.start(fn ->
        :ok = enter(20)
        :ok = enter(:infinity)
        Process.sleep(30)
        :done
      end)

    assert {{:done, :done}, _task} = PluginTask.await(task)
  end

  test "names the plugin that takes too long, or takes the task down" do
    for {code, timeout, reason} <- [
          {fn -> Process.sleep(:infinity) end, 20, :timeout},
          {fn -> Process.exit(self(), :kill) end, 5_000, {:exit, :killed}}
        ] do
      task =
        PluginTask.start(fn ->
          :ok = enter(timeout)
          code.()
        end)

      assert {{:crash, crash}, _task} = PluginTask.await(task)
      assert crash == %PluginCrash{plugin: Enum, callback: :map, reason: reason}
      monitor = Process.monitor(task.pid)
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    end
  end

  test "doesn't enter a callback again that broke before" do
    crash = %PluginCrash{plugin: Enum, callback: :map, reason: :timeout}
    task = PluginTask.start(fn -> {enter(20), enter(20, :each)} end, %{{Enum, :map} => crash})
    assert {{:done, {{:crash, ^crash}, :ok}}, _task} = PluginTask.await(task)
  end

  test "a callback may not leave a linked process behind" do
    test = self()

    link = fn ->
      answer = PluginConfig.call(%PluginConfig{module: Helper}, :link, [test])
      # Long enough for the end of that process to get here, if it still could.
      Process.sleep(20)
      answer
    end

    assert {{:done, {:ok, _answer}}, task} = link |> PluginTask.start() |> PluginTask.await()
    assert task.notices == [{:left_processes, Helper, :link}]
    assert_receive {:linked, pid}
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  test "a crash without a plugin to blame is one of the kernel" do
    task = PluginTask.start(fn -> Process.exit(self(), :kill) end)
    assert {:shifu_kernel, {:exit, :killed}} = catch_exit(PluginTask.await(task))
  end

  test "a stop and a question for the status don't have to wait for it" do
    task = PluginTask.start(fn -> receive do: (:go -> :done) end)

    status = ask(:status)
    assert {{:asked, ^status, :status}, task} = PluginTask.await(task, [:calls])
    stop = ask({:stop, :entry})
    assert {{:asked, ^stop, {:stop, :entry}}, task} = PluginTask.await(task, [:calls])

    input = ask({:take, :entry})
    ask(:status)
    send(task.pid, :go)
    assert {{:done, :done}, _task} = PluginTask.await(task)
    assert_received {:"$gen_call", ^input, {:take, :entry}}
    assert_received {:"$gen_call", _from, :status}
  end

  test "can run under a supervisor" do
    supervisor = start_supervised!(DynamicSupervisor)
    task = PluginTask.start(fn -> receive do: (:go -> :done) end, %{}, supervisor)

    pid = task.pid
    assert [{_id, ^pid, :worker, _modules}] = DynamicSupervisor.which_children(supervisor)
    send(pid, :go)
    assert {{:done, :done}, _task} = PluginTask.await(task)
  end

  test "leaves nothing behind when it is killed" do
    test = self()

    task =
      PluginTask.start(fn ->
        :ok = enter(1_000)
        send(test, :there)
        Process.sleep(:infinity)
      end)

    assert_receive :there
    assert PluginTask.kill(task) == :ok

    # This one is done by then.
    task = PluginTask.start(fn -> :done end)
    monitor = Process.monitor(task.pid)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    assert PluginTask.kill(task) == :ok
    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "knows whether it is inside a task" do
    refute PluginTask.inside?()
    # Outside of one there is nobody to tell.
    assert enter(20) == :ok
    task = PluginTask.start(&PluginTask.inside?/0)
    assert {{:done, true}, _task} = PluginTask.await(task)
  end
end
