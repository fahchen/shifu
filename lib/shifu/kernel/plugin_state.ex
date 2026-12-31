defmodule Shifu.Kernel.PluginState do
  @moduledoc """
  How the processes of a plugin are doing, as a state machine.

      :no_processes

      :starting ── :started ──> :running ── :ended ──> :stopped
          └─────── :failed ────────────────────────────────^

  A plugin without `:children` is `:no_processes` for good. What is `:stopped` starts
  again with the Session, or if the plugin gets other options. Then it begins anew. So
  does any plugin whose `Shifu.Kernel.Plugin` broke: it is `:starting` until that is back.
  """

  @type t :: :no_processes | :starting | :running | :stopped

  @typedoc """
    * `:started` - all of its processes have started
    * `:failed` - one of them didn't, so none runs. While it is `:running`, that is because
      its supervisor gave up just as the plugin was configured anew.
    * `:ended` - they crashed too often, and their supervisor gave up
  """
  @type event :: :started | :failed | :ended

  @doc "The state of a plugin when its processes are about to start."
  @spec new(processes? :: boolean()) :: t()
  def new(true), do: :starting
  def new(false), do: :no_processes

  @doc """
  The state after the event, or `:error` if it can't happen in this one.

  That is one that has nothing to say any more, such as the end of what is being replaced.
  """
  @spec next(t(), event()) :: {:ok, t()} | :error
  def next(:starting, :started), do: {:ok, :running}
  def next(:starting, :failed), do: {:ok, :stopped}
  def next(:running, event) when event in [:ended, :failed], do: {:ok, :stopped}
  def next(_state, _event), do: :error
end
