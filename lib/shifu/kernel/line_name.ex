defmodule Shifu.Kernel.LineName do
  @moduledoc """
  The names of a Session as one of its branches sees them, for `:via`.

  The agent of a branch is the agent of the Session. Under it,
  `Shifu.Plugin.name/2` finds the process of the line itself first, and then that of
  the line it was opened from, up to the main line, whose processes a branch shares.

  It goes up only for a key that isn't of the line itself: one that is must not be
  answered for with the process of another list, also while it is gone. The
  `Shifu.Kernel.PluginManager` of a branch keeps the keys that its processes have
  registered beside its own name, and nothing there while not all of them are
  started. Without that the lookup finds nothing.

  `init` of a plugin that a branch starts processes for gets `own/2` instead: a name
  is looked up before it is registered, so one that found the shared process could
  not be taken for the line's own.
  """

  alias Shifu.Kernel.Names

  @doc "The name of the agent of a Session, as a line of it sees it."
  @spec agent(String.t(), String.t() | nil) :: GenServer.name()
  def agent(session_id, nil), do: Names.via({:agent, session_id})
  def agent(session_id, branch), do: {:via, __MODULE__, {:agent, {session_id, branch}}}

  @doc "The name of the agent, under which names are those of the line alone."
  @spec own(String.t(), String.t() | nil) :: GenServer.name()
  def own(session_id, nil), do: agent(session_id, nil)
  def own(session_id, branch), do: {:via, __MODULE__, {:own, {session_id, branch}}}

  # What `:via` asks of a module.

  @doc false
  @spec whereis_name(term()) :: pid() | :undefined
  def whereis_name({view, {session_id, _branch}}) when view in [:agent, :own],
    do: registered({:agent, session_id})

  def whereis_name({:child, {session_id, branch} = line, key}) do
    case registered({:child, line, key}) do
      :undefined ->
        if shared?(line, key),
          do: whereis_name({:child, Names.line(session_id, parent(branch)), key}),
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
    case Names.lookup({:plugin_manager, line}) do
      {_pid, %MapSet{} = own} -> not MapSet.member?(own, key)
      _not_known -> false
    end
  end

  # "21/25" was opened from "21", and that from the main line.
  defp parent(branch) do
    case branch |> String.split("/") |> Enum.drop(-1) do
      [] -> nil
      names -> Enum.join(names, "/")
    end
  end
end
