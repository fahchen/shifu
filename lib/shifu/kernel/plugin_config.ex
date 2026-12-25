defmodule Shifu.Kernel.PluginConfig do
  @moduledoc """
  A plugin as it is configured for one Session.
  """

  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.PluginTask
  alias Shifu.PluginCrash

  @enforce_keys [:module]
  defstruct [:module, opts: [], on_crash: :stop, timeout: 5_000]

  @type t :: %__MODULE__{
          module: module(),
          opts: keyword(),
          on_crash: :stop | :skip,
          timeout: timeout()
        }

  @doc """
  Calls a callback and turns anything but a normal return into a crash.

  A callback that takes too long, or its process with it, is dealt with in
  `Shifu.Kernel.PluginTask`.
  """
  @spec call(t(), atom(), [term()]) :: {:ok, term()} | {:crash, PluginCrash.t()}
  def call(%__MODULE__{} = plugin, callback, args) do
    with :ok <- PluginTask.enter(plugin, callback) do
      links = links()
      result = run(plugin.module, callback, args)

      case links() -- links do
        [] -> result
        left -> left_behind(plugin, callback, left)
      end
    end
  end

  defp run(module, callback, args) do
    {:ok, apply(module, callback, args)}
  catch
    kind, reason ->
      crash = %PluginCrash{
        plugin: module,
        callback: callback,
        reason: normalize(kind, reason, __STACKTRACE__),
        stacktrace: Crash.without_args(__STACKTRACE__)
      }

      {:crash, crash}
  end

  # If such a process died later, that would look like the crash of whichever
  # plugin is asked by then.
  defp left_behind(plugin, callback, links) do
    for link <- links do
      Process.unlink(link)
      Process.exit(link, :kill)
    end

    wrong_answer(plugin, callback, :left_linked_processes)
  end

  defp links, do: self() |> Process.info(:links) |> elem(1) |> Enum.filter(&is_pid/1)

  @doc "A crash for a callback that did return, but with a wrong answer."
  @spec wrong_answer(t(), atom(), term()) :: {:crash, PluginCrash.t()}
  def wrong_answer(%__MODULE__{module: module}, callback, reason),
    do: {:crash, %PluginCrash{plugin: module, callback: callback, reason: reason}}

  defp normalize(:error, reason, stacktrace), do: Exception.normalize(:error, reason, stacktrace)
  defp normalize(kind, reason, _stacktrace), do: {kind, reason}
end
