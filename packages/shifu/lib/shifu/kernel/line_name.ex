defmodule Shifu.Kernel.LineName do
  @moduledoc """
  The names of the `Shifu.Kernel.Thread` of a line, and of the processes that plugins bring
  along as that line sees them, for `:via`.

  With the name of a line `Shifu.Plugin.name/2` finds the process of the line itself first,
  and then that of the line it was opened from, up to the main line, whose processes a fork
  shares.

  It goes up only for a key that isn't of the line itself: one that is must not be
  answered for with the process of another list, also while it is gone. The
  `Shifu.Kernel.Thread` of a fork keeps the keys that its processes have registered
  beside its own name, and nothing there while not all of them are started. Without
  that the lookup finds nothing.

  `init` of a plugin that a fork starts processes for gets `own/2` instead: a name
  is looked up before it is registered, so one that found the shared process could
  not be taken for the line's own.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names

  @main Lines.main()

  @doc "The name of the thread of a line."
  @spec thread(String.t(), Entry.line()) :: GenServer.name()
  def thread(session_id, @main), do: Names.via({:thread, session_id})
  def thread(session_id, line), do: {:via, __MODULE__, {:thread, {session_id, line}}}

  @doc "The same, but the names under it are those of the line alone."
  @spec own(String.t(), Entry.line()) :: GenServer.name()
  def own(session_id, @main), do: thread(session_id, @main)
  def own(session_id, line), do: {:via, __MODULE__, {:own, {session_id, line}}}

  @doc "Which line of which Session such a name stands for."
  @spec line(GenServer.name()) :: {String.t(), Entry.line()}
  def line({:via, Registry, {Shifu.Registry, {:thread, session_id}}}), do: {session_id, @main}
  def line({:via, __MODULE__, {_view, {session_id, line}}}), do: {session_id, line}

  # What `:via` asks of a module.

  @doc false
  @spec whereis_name(term()) :: pid() | :undefined
  def whereis_name({view, line}) when view in [:thread, :own], do: registered({:thread, line})

  def whereis_name({:child, {session_id, name} = line, key}) do
    case registered({:child, line, key}) do
      :undefined ->
        if shared?(line, key),
          do: whereis_name({:child, Names.line(session_id, Lines.parent(name)), key}),
          else: :undefined

      pid ->
        pid
    end
  end

  def whereis_name({:child, session_id, key}), do: registered({:child, session_id, key})

  @doc false
  @spec register_name(term(), pid()) :: :yes | :no
  def register_name({:child, _line, _key} = name, pid),
    do: Registry.register_name({Shifu.Registry, name}, pid)

  @doc false
  @spec unregister_name(term()) :: term()
  def unregister_name({:child, _line, _key} = name),
    do: Registry.unregister_name({Shifu.Registry, name})

  @doc false
  @spec send(term(), term()) :: pid()
  def send(name, message) do
    case whereis_name(name) do
      :undefined ->
        exit({:badarg, {name, message}})

      pid ->
        Kernel.send(pid, message)
        pid
    end
  end

  defp registered(key), do: Registry.whereis_name({Shifu.Registry, key})

  # Known not to be a key of the line itself.
  defp shared?(line, key) do
    case Names.lookup({:thread, line}) do
      {_pid, %MapSet{} = own} -> not MapSet.member?(own, key)
      _not_known -> false
    end
  end
end
