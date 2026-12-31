defmodule Shifu.Traced do
  @moduledoc """
  Finds out what a function calls on its way, for what leaves no other trace.
  """

  @doc """
  Runs `work` in a process of its own, and returns the arguments of each call of `mfa` that
  this process and those it starts have made.

  Nothing else that is traced at the same time gets in the way.
  """
  @spec calls(mfa(), (-> term())) :: [[term()]]
  def calls({module, function, _arity} = mfa, work) do
    {:module, ^module} = Code.ensure_loaded(module)
    session = :trace.session_create(__MODULE__, self(), [])
    task = Task.async(fn -> receive(do: (:go -> work.())) end)

    1 = :trace.process(session, task.pid, true, [:call, :set_on_spawn])
    1 = :trace.function(session, mfa, true, [:local])
    send(task.pid, :go)
    _result = Task.await(task)
    delivered = :trace.delivered(session, :all)

    receive do
      {:trace_delivered, :all, ^delivered} -> :ok
    end

    true = :trace.session_destroy(session)
    arguments(module, function)
  end

  defp arguments(module, function) do
    receive do
      {:trace, _pid, :call, {^module, ^function, arguments}} ->
        [arguments | arguments(module, function)]
    after
      0 -> []
    end
  end
end
