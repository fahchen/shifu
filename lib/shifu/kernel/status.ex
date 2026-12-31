defmodule Shifu.Kernel.Status do
  @moduledoc """
  What `Shifu.status/1` answers.
  """

  alias Shifu.Kernel.PluginState
  alias Shifu.Kernel.Runtime
  alias Shifu.Plugin

  @doc "The status, also while a group is going on."
  @spec of(Runtime.t(), %{optional(Plugin.id()) => PluginState.t()}) :: map()
  def of(%Runtime{starting?: true}, plugins), do: starting(plugins)
  def of(%Runtime{kernel: nil}, plugins), do: %{state: :rebuilding, plugins: plugins}

  def of(%Runtime{kernel: %{session: session} = kernel} = runtime, plugins) do
    %{
      state: :ready,
      position: {session.line, session.number},
      behind: behind(runtime.behind),
      run: session.run,
      calls: Map.filter(session.calls, fn {_id, call} -> call.outcome == nil end),
      held: runtime.idle.held,
      wait: runtime.idle.wait,
      broken: broken(runtime) ++ Map.values(kernel.skipped),
      plugins: plugins,
      assigns: session.assigns
    }
  end

  @doc "The status of a line that isn't ready."
  @spec starting(%{optional(Plugin.id()) => PluginState.t()}) :: map()
  def starting(plugins), do: %{state: :starting, plugins: plugins}

  # A result that a plugin broke on still waits for it, also after groups in which it
  # had nothing to do.
  defp broken(runtime) do
    waiting = for {_id, %{crash: crash}} when crash != nil <- runtime.calls.open, do: crash

    runtime.crash
    |> List.wrap()
    |> Enum.concat(waiting)
    |> Enum.uniq_by(& &1.plugin)
  end

  defp behind(nil), do: 0
  defp behind({_seen, entries}), do: length(entries)
end
