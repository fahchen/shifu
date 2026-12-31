defmodule Shifu.Kernel.CallbackTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.PluginConfig
  alias Shifu.PluginCrash
  alias Shifu.Session

  # Not a real plugin, but one the kernel would call the same way.
  defmodule Helper do
    def link(test) do
      pid = spawn_link(fn -> Process.sleep(:infinity) end)
      send(test, {:linked, pid})
    end

    def run(function), do: function.()
    def check_entry(_session, _entry), do: :maybe
  end

  @helper %PluginConfig{module: Helper, as: :mine}

  defp good(answer), do: {:ok, answer}

  test "returns what the check makes of the answer" do
    assert Callback.call(@helper, :run, [fn -> 1 end], &{:ok, &1 + 1}) == {:ok, 2}
  end

  test "a check may take what the callback was asked with as well" do
    function = fn -> 1 end
    assert Callback.call(@helper, :run, [function], &{:ok, {&1, &2}}) == {:ok, {1, [function]}}
  end

  test "a throw and an exit count as a crash too" do
    for {kind, function} <- [throw: fn -> throw(:up) end, exit: fn -> exit(:up) end] do
      assert {:crash, %PluginCrash{reason: {^kind, :up}, stacktrace: [_call | _callers]}} =
               Callback.call(@helper, :run, [function], &good/1)
    end
  end

  test "a wrong answer is a crash that says what the callback was asked about" do
    session = Session.new("s_1")
    entry = Entry.call_requested("lint", %{})
    refused = fn :maybe -> {:error, :bad} end

    assert Callback.call(@helper, :check_entry, [session, entry], refused) ==
             {:crash,
              %PluginCrash{
                plugin: {Helper, :mine},
                callback: :check_entry,
                about: {:call_requested, "lint"},
                reason: :bad,
                stacktrace: []
              }}
  end

  test "a callback may not leave a linked process behind" do
    test = self()

    link = fn ->
      answer = Callback.call(@helper, :link, [test], &good/1)
      # Long enough for the end of that process to get here, if it still could.
      Process.sleep(20)
      {:returned, answer}
    end

    task = Task.async(fn -> Callback.inside(link) end)
    assert_receive {:linked, pid}
    assert {{:returned, {:ok, _answer}}, notices} = Task.await(task)
    assert notices == [{:left_processes, {Helper, :mine}, :link}]
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  test "knows whether it is inside, and keeps what is told there" do
    refute Callback.inside?()
    # Nobody waits for it here.
    assert Callback.tell(:nothing) == :ok

    told = fn ->
      :ok = Callback.tell(:first)
      :ok = Callback.tell(:second)
      Callback.inside?()
    end

    assert Task.await(Task.async(fn -> Callback.inside(told) end)) == {true, [:first, :second]}
    refute Callback.inside?()
  end
end
