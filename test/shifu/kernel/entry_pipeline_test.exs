defmodule Shifu.Kernel.EntryPipelineTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.PluginConfig
  alias Shifu.PluginCrash

  # Not a real plugin, but one the kernel would call the same way.
  defmodule Helper do
    def link(test) do
      pid = spawn_link(fn -> Process.sleep(:infinity) end)
      send(test, {:linked, pid})
    end
  end

  defp enter(timeout, callback \\ :map),
    do: EntryPipeline.enter(%PluginConfig{module: Enum, timeout: timeout}, callback)

  defp start(fun, known \\ %{}) do
    supervisor = start_supervised!(Task.Supervisor, id: make_ref())
    EntryPipeline.start(supervisor, fun, known)
  end

  # What a GenServer does with its messages.
  defp await(task) do
    message =
      receive do
        {:"$gen_cast", message} -> message
        message -> message
      end

    case EntryPipeline.news(task, message) do
      {:goes_on, task} -> await(task)
      news -> news
    end
  end

  test "returns what the function does, and what it tells" do
    task =
      start(fn ->
        :ok = enter(20)
        :ok = EntryPipeline.tell(:first)
        :ok = enter(:infinity)
        Process.sleep(30)
        :ok = EntryPipeline.tell(:second)
        :done
      end)

    assert await(task) == {:done, :done, [:first, :second]}
    # The time of the first one is over, and nobody hears of it.
    refute_receive _anything, 20
  end

  test "names the plugin that takes too long, or takes the task down" do
    for {code, timeout, reason} <- [
          {fn -> Process.sleep(:infinity) end, 20, :timeout},
          {fn -> Process.exit(self(), :kill) end, 5_000, {:exit, :killed}}
        ] do
      task =
        start(fn ->
          :ok = enter(:infinity, :each)
          :ok = enter(timeout)
          code.()
        end)

      assert await(task) == {:crash, %PluginCrash{plugin: Enum, callback: :map, reason: reason}}
      refute Process.alive?(task.task.pid)
      refute_received _anything
    end
  end

  test "doesn't enter a callback again that broke before" do
    crash = %PluginCrash{plugin: Enum, callback: :map, reason: :timeout}
    task = start(fn -> {enter(20), enter(20, :each)} end, %{{Enum, :map} => crash})
    assert await(task) == {:done, {{:crash, crash}, :ok}, []}
  end

  test "a callback may not leave a linked process behind" do
    test = self()

    link = fn ->
      answer = PluginConfig.call(%PluginConfig{module: Helper}, :link, [test])
      # Long enough for the end of that process to get here, if it still could.
      Process.sleep(20)
      send(test, :there)
      {:returned, answer}
    end

    task = start(link)
    assert_receive {:linked, pid}
    assert_receive :there
    assert {:done, {:returned, {:ok, _answer}}, notices} = await(task)
    assert notices == [{:left_processes, Helper, :link}]
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  test "a crash without a plugin to blame is one of the kernel" do
    task = start(fn -> Process.exit(self(), :kill) end)
    assert {:shifu_kernel, {:exit, :killed}} = catch_exit(await(task))
  end

  test "has nothing to say about other messages" do
    task = start(fn -> receive do: (:go -> :done) end)
    late = {EntryPipeline, make_ref(), {%PluginConfig{module: Enum}, :map}}

    for message <- [:wake, late, {make_ref(), {:done, []}}, {:timeout, make_ref(), EntryPipeline}],
        do: assert(EntryPipeline.news(task, message) == :none)

    send(task.task.pid, :go)
    assert await(task) == {:done, :done, []}
  end

  test "leaves nothing behind when it is killed" do
    test = self()

    task =
      start(fn ->
        :ok = enter(20)
        send(test, :there)
        Process.sleep(:infinity)
      end)

    assert_receive {:"$gen_cast", entered}
    assert_receive :there
    assert {:goes_on, task} = EntryPipeline.news(task, entered)
    assert EntryPipeline.kill(task) == :ok
    refute Process.alive?(task.task.pid)
    refute_receive _anything, 40

    # This one is done by then.
    task = start(fn -> :done end)
    monitor = Process.monitor(task.task.pid)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    assert EntryPipeline.kill(task) == :ok
    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "knows whether it is inside a task" do
    refute EntryPipeline.inside?()
    # Outside of one there is nobody to tell.
    assert enter(20) == :ok
    assert EntryPipeline.tell(:nothing) == :ok
    assert await(start(&EntryPipeline.inside?/0)) == {:done, true, []}
  end

  test "ends the tasks whose owner is gone" do
    supervisor = start_supervised!(Task.Supervisor)
    test = self()

    owner =
      spawn(fn ->
        task = Task.Supervisor.async_nolink(supervisor, fn -> Process.sleep(:infinity) end)
        send(test, {:orphan, task.pid})
      end)

    assert_receive {:orphan, orphan}
    monitor = Process.monitor(owner)
    assert_receive {:DOWN, ^monitor, :process, ^owner, _reason}
    mine = Task.Supervisor.async_nolink(supervisor, fn -> Process.sleep(:infinity) end)

    monitor = Process.monitor(orphan)
    assert EntryPipeline.end_orphans(supervisor) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^orphan, :killed}
    assert Process.alive?(mine.pid)
  end
end
