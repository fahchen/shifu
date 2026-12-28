defmodule Shifu.Kernel.PluginConfig do
  @moduledoc """
  A plugin as it is configured for one Session.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Plugin
  alias Shifu.PluginCrash
  alias Shifu.Session

  @typedoc "What happens once every try has failed, see `Shifu.Plugin`."
  @type mark :: :skip | :fail_run

  typed_structor do
    field :module, module(), enforce: true
    field :as, atom()
    field :opts, keyword(), default: []
    field :on_crash, mark(), default: :skip
    field :timeout, timeout(), default: 5_000
    field :init_timeout, timeout(), default: 30_000
  end

  @doc "What tells the plugin apart from the others, also on the Tape."
  @spec id(t()) :: Plugin.id()
  def id(%__MODULE__{module: module, as: nil}), do: module
  def id(%__MODULE__{module: module, as: as}), do: {module, as}

  @doc """
  Calls a callback and turns anything but a normal return into a crash.

  Processes that it leaves linked are ended.

  A callback that takes too long, or its process with it, is dealt with in
  `Shifu.Kernel.EntryPipeline`.
  """
  @spec call(t(), atom(), [term()]) :: {:ok, term()} | {:crash, PluginCrash.t()}
  def call(%__MODULE__{} = plugin, callback, args) do
    about = about(args)

    with :ok <- EntryPipeline.enter(plugin, callback, about) do
      links = links()
      result = run(plugin, callback, about, args)
      if match?({:ok, _answer}, result), do: EntryPipeline.worked(plugin, callback, about)

      end_left(plugin, callback, links() -- links)
      result
    end
  end

  # Each kind of entry is counted by itself: a plugin may break on the calls of one tool
  # and work with all others.
  defp about([%Session{calls: calls}, %Entry{type: type, data: data}]) do
    case data do
      %{tool: tool} -> {type, tool}
      %{call_id: id} when is_map_key(calls, id) -> {type, calls[id].tool}
      _other -> type
    end
  end

  defp about(_of_no_entry), do: nil

  defp run(plugin, callback, about, args) do
    {:ok, apply(plugin.module, callback, args)}
  catch
    kind, reason ->
      crash = %PluginCrash{
        plugin: id(plugin),
        callback: callback,
        about: about,
        reason: normalize(kind, reason, __STACKTRACE__),
        stacktrace: Crash.without_args(__STACKTRACE__)
      }

      {:crash, crash}
  end

  defp end_left(_plugin, _callback, []), do: :ok

  # If such a process died later, that would look like the crash of whichever
  # plugin is asked by then.
  defp end_left(plugin, callback, links) do
    for link <- links do
      Process.unlink(link)
      Process.exit(link, :kill)
    end

    EntryPipeline.tell({:left_processes, id(plugin), callback})
  end

  defp links, do: self() |> Process.info(:links) |> elem(1) |> Enum.filter(&is_pid/1)

  @doc "A crash for a callback that did return, but with a wrong answer."
  @spec wrong_answer(t(), atom(), term()) :: {:crash, PluginCrash.t()}
  def wrong_answer(%__MODULE__{} = plugin, callback, reason) do
    about = EntryPipeline.about()
    {:crash, %PluginCrash{plugin: id(plugin), callback: callback, about: about, reason: reason}}
  end

  defp normalize(:error, reason, stacktrace), do: Exception.normalize(:error, reason, stacktrace)
  defp normalize(kind, reason, _stacktrace), do: {kind, Crash.without_args(reason)}
end
