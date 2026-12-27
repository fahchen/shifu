defmodule Shifu.Kernel.PluginState do
  @moduledoc """
  How the processes of a plugin are doing, as a state machine.

      :no_processes

      :starting ── :started ──> :running ── :ended ──> :stopped
          ├─────── :failed ────────────────────────────────^
          ^                                                │
          └────────────────── :restarted ──────────────────┘

  A plugin without `:children` is `:no_processes` for good. What is `:stopped` starts
  again with the Session, or if the supervisor of all plugins had to be restarted.
  """

  @type t :: :no_processes | :starting | :running | :stopped

  @typedoc """
    * `:started` - all of its processes have started
    * `:failed` - one of them didn't, so none runs
    * `:ended` - they crashed too often, and their supervisor gave up
    * `:restarted` - they have a new supervisor, which has none of them yet
  """
  @type event :: :started | :failed | :ended | :restarted

  @doc "The state of a plugin when its Session starts."
  @spec new(processes? :: boolean()) :: t()
  def new(true), do: :starting
  def new(false), do: :no_processes

  @doc """
  The state after the event, or `:error` if it can't happen in this one.

  That is one the agent has heard of already, see `Shifu.Kernel.PluginStarter`.
  """
  @spec next(t(), event()) :: {:ok, t()} | :error
  def next(:starting, :started), do: {:ok, :running}
  def next(:starting, :failed), do: {:ok, :stopped}
  def next(:running, :ended), do: {:ok, :stopped}
  def next(:stopped, :restarted), do: {:ok, :starting}
  def next(_state, _event), do: :error
end
