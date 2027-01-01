defmodule Shifu.Kernel.CrashTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Crash

  @location [file: ~c"lib/a.ex", line: 1]
  @stacktrace [{Enum, :map, ["secret", 1], @location}, {A, :b, 2, @location}]

  test "a text is one line, without a stacktrace and arguments" do
    oops = %RuntimeError{message: "oops"}

    for {reason, text} <- [
          {:killed, "killed"},
          {:oops, ":oops"},
          {{oops, @stacktrace}, "** (RuntimeError) oops"},
          {{:function_clause, @stacktrace},
           "** (FunctionClauseError) no function clause matching in Enum.map/2"},
          {{:timeout, {GenServer, :call, [self(), "secret", 5_000]}},
           "exited in GenServer.call/3: time out"},
          {{{oops, @stacktrace}, {Task, :await, ["secret", 5_000]}},
           "exited in Task.await/2: ** (RuntimeError) oops"}
        ],
        do: assert(Crash.text(:exit, reason) == text)

    assert Crash.text(:error, oops, @stacktrace) == "** (RuntimeError) oops"
    assert Crash.text(:throw, :oops) == "** (throw) :oops"
  end

  test "nothing is left of arguments" do
    trace = [{Enum, :map, 2, @location}, {A, :b, 2, @location}]
    assert Crash.without_args(@stacktrace) == trace
    assert Crash.without_args([]) == []
    assert Crash.without_args(:killed) == :killed
    assert Crash.without_args({:badarg, @stacktrace}) == {:badarg, trace}
    # Of a supervisor.
    inner = {:failed_to_start_child, 1, {:EXIT, {:undef, @stacktrace}}}

    assert Crash.without_args({:shutdown, inner}) ==
             {:shutdown, {:failed_to_start_child, 1, {:EXIT, {:undef, trace}}}}

    assert Crash.without_args({{:badarg, @stacktrace}, {Task, :await, ["secret", 5_000]}}) ==
             {{:badarg, trace}, {Task, :await, 2}}

    late = {:timeout, {GenServer, :call, [self(), "secret", 5_000]}}
    assert Crash.without_args({:shutdown, late}) == {:shutdown, {:timeout, {GenServer, :call, 3}}}

    assert Crash.without_args({late, @stacktrace}) ==
             {{:timeout, {GenServer, :call, 3}}, trace}
  end
end
