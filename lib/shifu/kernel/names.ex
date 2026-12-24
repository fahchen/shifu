defmodule Shifu.Kernel.Names do
  @moduledoc """
  The registered names of the processes of a Session.

  They survive a restart of the process, which a pid doesn't.
  """

  alias Shifu.Entry

  @type key ::
          {:session, String.t()}
          | {:agent, String.t()}
          | {:plugin, String.t(), module()}
          | {:child, String.t(), term()}
          | {:workers, String.t()}
          | {:call, String.t(), Entry.call_id()}

  @doc "The name to register a process under, and to call it by."
  @spec via(key()) :: {:via, Registry, {Shifu.Registry, key()}}
  def via(key), do: {:via, Registry, {Shifu.Registry, key}}

  @doc "The process with that name right now."
  @spec whereis(key()) :: pid() | nil
  def whereis(key) do
    case Registry.lookup(Shifu.Registry, key) do
      # A name may outlive its process for a moment.
      [{pid, _value}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end
end
