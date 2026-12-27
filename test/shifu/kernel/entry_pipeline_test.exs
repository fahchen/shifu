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

  describe "a single callback" do
    defmodule Single do
      def run(fun), do: fun.()
    end

    defp call(fun, timeout \\ 5_000) do
      supervisor = start_supervised!(Task.Supervisor, id: make_ref())
      EntryPipeline.call(supervisor, %PluginConfig{module: Single, timeout: timeout}, :run, [fun])
    end

    defp crash(reason), do: %PluginCrash{plugin: Single, callback: :run, reason: reason}

    test "is waited for, and is inside a task" do
      assert call(&EntryPipeline.inside?/0) == {{:ok, true}, []}
      assert call(fn -> EntryPipeline.tell(:notice) end) == {{:ok, :ok}, [:notice]}
    end

    test "that breaks or takes too long is a crash, and leaves nothing behind" do
      assert {{:crash, %PluginCrash{reason: %RuntimeError{}}}, []} = call(fn -> raise "oops" end)

      assert call(fn -> Process.exit(self(), :kill) end) ==
               {{:crash, crash({:exit, :killed})}, []}

      assert call(fn -> Process.sleep(:infinity) end, 20) == {{:crash, crash(:timeout)}, []}
      refute_received _anything
    end
  end
end
