defmodule Shifu.Kernel.Status do
  @moduledoc """
  What `Shifu.status/1` answers.
  """

  alias Shifu.Kernel.CallFlow
  alias Shifu.Kernel.Runtime

  @doc "The status, also while a round is going on."
  @spec of(Runtime.t()) :: map()
  def of(%Runtime{kernel: nil}), do: %{state: :rebuilding}

  def of(%Runtime{kernel: %{session: session} = kernel} = runtime) do
    Map.merge(CallFlow.status(runtime), %{
      state: :ready,
      position: session.position,
      behind: behind(runtime.behind),
      run: session.run,
      calls: Map.filter(session.calls, fn {_id, call} -> call.outcome == nil end),
      held: runtime.idle.held,
      wait: runtime.idle.wait,
      broken: List.wrap(runtime.crash) ++ Map.values(kernel.skipped),
      assigns: session.assigns
    })
  end

  defp behind(nil), do: 0
  defp behind({_seen, entries}), do: length(entries)
end
