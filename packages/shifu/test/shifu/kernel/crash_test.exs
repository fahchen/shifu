defmodule Shifu.Kernel.CrashTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Crash
  alias Shifu.Whisper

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

  test "a text has the message of an exception and names, and no values" do
    broken = %Whisper{seen: "whisper"}

    for {kind, reason, text} <- [
          {:throw, {:bad, "whisper"}, "** (throw) {:bad, ...}"},
          {:throw, %{token: "whisper"}, "** (throw) ..."},
          {:throw, 4711, "** (throw) ..."},
          {:error, {:bad, "whisper"}, "** (ErlangError) {:bad, ...}"},
          {:exit, {{broken, @stacktrace}, {GenServer, :call, 3}},
           "exited in GenServer.call/3: ** (Shifu.Whisper) it broke"},
          {:exit, {broken, []}, "** (Shifu.Whisper) it broke"},
          {:exit, {{:bad, "whisper"}, @stacktrace}, "** (ErlangError) {:bad, ...}"},
          {:exit, {:shutdown, {:failed_to_start_child, "whisper", {:EXIT, {:bad, ~c"whisper"}}}},
           "shutdown: failed to start child: ...: {:bad, ...}"},
          {:exit, "whisper", "..."}
        ],
        do: assert(Crash.text(kind, reason) == text)
  end

  test "what is shown of a term says where the Tape is wrong, and shows no values" do
    broken = %Whisper{seen: "whisper"}

    for {term, shown} <- [
          {{:corrupt, {"main", 3}}, ~s({:corrupt, {"main", 3}})},
          {{:unknown_version, {"main", 3}, 9}, ~s({:unknown_version, {"main", 3}, 9})},
          {{:corrupt, "whisper"}, "{:corrupt, ...}"},
          {{:error, broken}, "{:error, ** (Shifu.Whisper) it broke}"},
          {{:exit, {:timeout, {GenServer, :call, 3}}},
           "{:exit, exited in GenServer.call/3: time out}"},
          {{:bad, {broken, @stacktrace}}, "{:bad, ** (Shifu.Whisper) it broke}"},
          {["whisper"], "..."}
        ],
        do: assert(Crash.shown(term) == shown)
  end

  test "the stacktrace is found wherever it is in a reason, and has no arguments" do
    trace = [{Enum, :map, 2, @location}, {A, :b, 2, @location}]
    broke = {:oops, @stacktrace}

    for reason <- [
          broke,
          {:exit, {broke, {GenServer, :call, 3}}},
          {:shutdown, {:failed_to_start_child, 1, {:EXIT, broke}}}
        ],
        do: assert(Crash.stacktrace(reason) == trace)

    assert Crash.stacktrace(:killed) == []
    assert Crash.stacktrace({:oops, {"whisper", 1, 2}}) == []
  end

  test "nothing is left of arguments" do
    trace = [{Enum, :map, 2, @location}, {A, :b, 2, @location}]
    assert Crash.calls(@stacktrace) == trace
    assert Crash.calls([]) == []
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

  test "what only looks like a stacktrace or a call is data, and isn't shown" do
    for data <- [
          [{:user, "whisper", 1, "x"}],
          [{:user, :name, 2, [file: "whisper"]}],
          [{:user, :name, 2, [file: [?a | "whisper"]]}],
          [{:user, :name, 2, [line: "whisper"]}],
          [{:user, :name, 2, ["whisper"]}],
          [{:user, :name, [1 | "whisper"], []}],
          [{:user, :name, -1, []}],
          [{A, :b, 2, @location} | "whisper"],
          [{A, :b, 2, @location}, "whisper"]
        ] do
      assert Crash.text(:exit, {:bad, data}) == "{:bad, ...}"
      assert Crash.shown({:bad, data}) == "{:bad, ...}"
      assert Crash.stacktrace({:bad, data}) == []
      assert Crash.without_args({:bad, data}) == {:bad, data}
    end

    for args <- [[1 | 2], -1, "whisper"] do
      reason = {:bad, {:a, :b, args}}
      assert Crash.text(:exit, reason) == "{:bad, {:a, :b, ...}}"
      assert Crash.stacktrace(reason) == []
      assert Crash.without_args(reason) == reason
    end
  end

  test "a stacktrace may have functions without a name, and what is no call is left out" do
    fun = fn -> nil end
    trace = [{fun, ["secret"], @location}, {A, :b, ["secret"], file: "secret"}]
    assert Crash.calls(trace) == [{fun, 1, @location}]
    assert Crash.stacktrace({:oops, [hd(trace)]}) == [{fun, 1, @location}]
    assert Crash.text(:error, :function_clause, trace) =~ "** (FunctionClauseError)"
  end
end
