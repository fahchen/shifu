defmodule Shifu.Kernel.Status do
  @moduledoc """
  What `Shifu.status/1` answers.
  """

  alias Shifu.Kernel.PluginState
  alias Shifu.Kernel.Queue
  alias Shifu.Kernel.Runtime
  alias Shifu.Plugin

  @doc "The status, also while a group is going on."
  @spec of(Runtime.t(), %{optional(Plugin.id()) => PluginState.t()}) :: map()
  def of(%Runtime{down: nil, starting?: true}, plugins), do: starting(plugins)
  def of(%Runtime{kernel: nil}, plugins), do: %{state: :storage_down, plugins: plugins}

  def of(%Runtime{kernel: %{session: session} = kernel} = runtime, plugins) do
    %{
      state: if(runtime.down, do: :storage_down, else: :ready),
      position: {session.line, session.number},
      behind: behind(runtime.behind),
      run: session.run,
      calls: Map.filter(session.calls, fn {_id, call} -> call.outcome == nil end),
      queue: Queue.count(runtime.queue),
      held: runtime.idle.held,
      wait: runtime.idle.wait,
      broken: List.wrap(runtime.crash) ++ Map.values(kernel.skipped),
      plugins: plugins,
      assigns: session.assigns
    }
  end

  @doc "The status of a line that isn't ready."
  @spec starting(%{optional(Plugin.id()) => PluginState.t()}) :: map()
  def starting(plugins), do: %{state: :starting, plugins: plugins}

  defp behind(nil), do: 0
  defp behind({_seen, entries}), do: length(entries)
end
