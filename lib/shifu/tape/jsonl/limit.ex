defmodule Shifu.Tape.Jsonl.Limit do
  @moduledoc """
  Ends work with files that takes too long.

  A file system that hangs may hold up a process for good, so the work is done by one
  of its own. What it does step by step has the time for each step: it says so with
  `further/0`.
  """

  @doc """
  What `fun` returns, or `{:error, :timeout}` once it hasn't got further for `timeout`
  milliseconds. If it breaks, this does. If the caller dies, the work ends, too.
  """
  @spec run(timeout(), (-> result)) :: result | {:error, :timeout} when result: term()
  def run(timeout, fun) do
    caller = self()
    # When it got further for the last time.
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, now())

    {pid, monitor} =
      Process.spawn(
        fn ->
          Process.put(__MODULE__, clock)
          done = attempt(fun)
          Process.unlink(caller)
          exit({__MODULE__, done})
        end,
        [:link, :monitor]
      )

    wait(pid, monitor, clock, timeout, timeout)
  end

  # A process that breaks by itself has what it worked on in the log.
  defp attempt(fun) do
    {:ok, fun.()}
  catch
    kind, reason -> {kind, reason, __STACKTRACE__}
  end

  defp wait(pid, monitor, clock, timeout, left) do
    receive do
      {:DOWN, ^monitor, :process, ^pid, {__MODULE__, {:ok, result}}} ->
        result

      {:DOWN, ^monitor, :process, ^pid, {__MODULE__, {kind, reason, stacktrace}}} ->
        :erlang.raise(kind, reason, stacktrace)
    after
      left ->
        case :atomics.get(clock, 1) + timeout - now() do
          left when left > 0 -> wait(pid, monitor, clock, timeout, left)
          _over -> stop(pid, monitor)
        end
    end
  end

  defp stop(pid, monitor) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    Process.demonitor(monitor, [:flush])
    {:error, :timeout}
  end

  @doc "Says that the work goes on. Does nothing outside of `run/2`."
  @spec further() :: :ok
  def further do
    clock = Process.get(__MODULE__)
    if clock, do: :atomics.put(clock, 1, now())
    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)
end
