defmodule Shifu.Examples.KeepUnclear do
  @moduledoc """
  Doesn't have the model go on when nobody knows what became of a call.

  The default loop leaves that to the model. Where a person should look first,
  this goes before it. The option `:tools` says for which tools. The Run ends as always,
  and no other one opens until somebody writes. That input tells the model what the
  person found.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_thread, opts), do: %{private: %{tools: opts[:tools], unclear: []}}

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_finished, data: %{outcome: :unknown, call_id: id}}) do
    if session.calls[id].tool in session.private.tools,
      do: put_private(session, :unclear, [id | session.private.unclear]),
      else: session
  end

  def apply_entry(session, %{type: :input_received}), do: put_private(session, :unclear, [])

  @impl Shifu.Plugin
  def propose(%{run: nil, private: %{unclear: [_id | _others] = unclear}}),
    do: {:wait, {:unknown_outcome, unclear}}

  def propose(_session), do: :pass
end
