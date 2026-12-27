defmodule Shifu.Kernel.PluginState do
  @moduledoc """
  How the processes of a plugin are doing, as a state machine.

      :no_processes

      :starting ── :started ──> :running ── :ended ──> :stopped
          └─────── :failed ────────────────────────────────^

  A plugin without `:children` is `:no_processes` for good. What is `:stopped` starts
  again with the Session, or if the supervisor of all plugins had to be restarted.
  Then it begins anew.
  """

  @type t :: :no_processes | :starting | :running | :stopped

  @typedoc """
    * `:started` - all of its processes have started
    * `:failed` - one of them didn't, so none runs
    * `:ended` - they crashed too often, and their supervisor gave up
  """
  @type event :: :started | :failed | :ended

  @doc "The state of a plugin when its processes are about to start."
  @spec new(processes? :: boolean()) :: t()
  def new(true), do: :starting
  def new(false), do: :no_processes

  @doc """
  The state after the event, or `:error` if it can't happen in this one.

  That is one the branch has heard of already.
  """
  @spec next(t(), event()) :: {:ok, t()} | :error
  def next(:starting, :started), do: {:ok, :running}
  def next(:starting, :failed), do: {:ok, :stopped}
  def next(:running, :ended), do: {:ok, :stopped}
  def next(_state, _event), do: :error
end
