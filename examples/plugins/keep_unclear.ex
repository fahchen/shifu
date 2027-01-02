defmodule Shifu.Examples.KeepUnclear do
  @moduledoc """
  Doesn't have the model go on when nobody knows what became of a call.

  The default loop leaves that to the model. Where a person should look first,
  this goes before it. The option `:tools` says for which tools. The Run ends as always,
  and no other one opens until somebody writes. That input tells the model what the
  person found.
  """

  use Shifu.Plugin

  @schema NimbleOptions.new!(tools: [type: {:list, :string}, required: true, redact: true])

  @impl Shifu.Plugin
  def init(_thread, opts) do
    opts = NimbleOptions.validate!(opts, @schema)
    %{private: %{tools: opts[:tools], unclear: []}}
  end

  @impl Shifu.Plugin
  # Those that were cut off with the Run have no entry of their own.
  def apply_entry(session, %{type: type} = entry) when type in [:run_restarted, :run_finished],
    do: entry |> lost_calls(session) |> Enum.reduce(session, &apply_entry(&2, &1))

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
