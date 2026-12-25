defmodule Shifu.Examples.KeepUnclear do
  @moduledoc """
  Has a Run wait when nobody knows what became of a call.

  The default loop leaves that to the model. Where a person should look first,
  this goes before it. The option `:tools` says for which tools. The next input
  goes on, and tells the model what the person found.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_agent, opts), do: %{private: %{tools: opts[:tools], unclear: []}}

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_finished, data: %{outcome: :unknown, call_id: id}}) do
    if session.calls[id].tool in session.private.tools,
      do: put_private(session, :unclear, [id | session.private.unclear]),
      else: session
  end

  def apply_entry(session, %{type: type}) when type in [:input_received, :run_finished],
    do: put_private(session, :unclear, [])

  def apply_entry(session, _entry), do: session

  @impl Shifu.Plugin
  def propose(%{private: %{unclear: []}}), do: :pass
  def propose(session), do: {:wait, {:unknown_outcome, session.private.unclear}}
end
