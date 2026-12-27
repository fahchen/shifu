defmodule Shifu.Kernel.Names do
  @moduledoc """
  The registered names of the processes of a Session.

  They survive a restart of the process, which a pid doesn't.
  """

  alias Shifu.Entry
  alias Shifu.Plugin

  @typedoc """
  Which line of which Session: the ID of the Session for the main one, and with the
  name of a branch beside it for any other.
  """
  @type line :: String.t() | {String.t(), String.t()}

  @type key ::
          {:session, String.t()}
          | {:agent, String.t()}
          | {:tape_writer, String.t()}
          | {:branch_supervisor, line()}
          | {:branch, line()}
          | {:branches, line()}
          | {:plugins, String.t()}
          | {:plugin_manager, String.t()}
          | {:plugin, String.t(), Plugin.id()}
          | {:child, String.t(), term()}
          | {:tool_runners, line()}
          | {:entry_pipelines, line()}
          | {:call, line(), Entry.call_id()}

  @doc "The line of a Session."
  @spec line(String.t(), Entry.branch()) :: line()
  def line(session_id, nil), do: session_id
  def line(session_id, branch), do: {session_id, branch}

  @doc "The branches of a Session that have a process."
  @spec branches(String.t()) :: [pid()]
  def branches(session_id) do
    match = {{{:branch, {session_id, :_}}, :"$1", :_}, [], [:"$1"]}
    Registry.select(Shifu.Registry, [match])
  end

  @doc "The name to register a process under, and to call it by."
  @spec via(key()) :: {:via, Registry, {Shifu.Registry, key()}}
  def via(key), do: {:via, Registry, {Shifu.Registry, key}}

  @doc "The same, with a value beside the name that `lookup/1` returns."
  @spec via(key(), term()) :: {:via, Registry, {Shifu.Registry, key(), term()}}
  def via(key, value), do: {:via, Registry, {Shifu.Registry, key, value}}

  @doc "The process with that name right now."
  @spec whereis(key()) :: pid() | nil
  def whereis(key), do: with({pid, _value} <- lookup(key), do: pid)

  @doc "The process with that name right now, and what it registered itself with."
  @spec lookup(key()) :: {pid(), term()} | nil
  def lookup(key) do
    case Registry.lookup(Shifu.Registry, key) do
      # A name may outlive its process for a moment.
      [{pid, _value} = found] -> if Process.alive?(pid), do: found
      [] -> nil
    end
  end
end
