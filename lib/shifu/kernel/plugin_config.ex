defmodule Shifu.Kernel.PluginConfig do
  @moduledoc """
  A plugin as it is configured for one Session.
  """

  alias Shifu.PluginCrash

  @enforce_keys [:module]
  defstruct [:module, opts: [], on_crash: :stop]

  @type t :: %__MODULE__{module: module(), opts: keyword(), on_crash: :stop | :skip}

  @doc """
  Calls a callback and turns anything but a normal return into a crash.
  """
  @spec call(t(), atom(), [term()]) :: {:ok, term()} | {:crash, PluginCrash.t()}
  def call(%__MODULE__{module: module}, callback, args) do
    {:ok, apply(module, callback, args)}
  catch
    kind, reason ->
      crash = %PluginCrash{
        plugin: module,
        callback: callback,
        reason: normalize(kind, reason, __STACKTRACE__),
        stacktrace: __STACKTRACE__
      }

      {:crash, crash}
  end

  @doc "A crash for a callback that did return, but with a wrong answer."
  @spec wrong_answer(t(), atom(), term()) :: {:crash, PluginCrash.t()}
  def wrong_answer(%__MODULE__{module: module}, callback, reason),
    do: {:crash, %PluginCrash{plugin: module, callback: callback, reason: reason}}

  defp normalize(:error, reason, stacktrace), do: Exception.normalize(:error, reason, stacktrace)
  defp normalize(kind, reason, _stacktrace), do: {kind, reason}
end
