defmodule Shifu.Examples.Budget do
  @moduledoc """
  Limits how often the model is asked before a person has to agree.

      plugins: [{Budget, max: 50}, MyModel, DefaultLoop]

  The request that would be one too many is held. The application sees it in the
  status of the Session, and appends `"budget_reset"` to go on.

  The count starts again with each Run that an input from outside starts, but not
  with one that a call in the background starts. Otherwise a model that changes
  something, waits for the tests and changes it again would never get to the limit.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_agent, opts), do: %{private: %{used: 0, max: Keyword.fetch!(opts, :max)}}

  @impl Shifu.Plugin
  def check_entry(%{private: private}, %{type: :call_requested, data: %{tool: "model"}}),
    do: if(private.used >= private.max, do: {:hold, :over_budget}, else: :ok)

  def check_entry(_session, _entry), do: :ok

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_requested, data: %{tool: "model"}}),
    do: put_private(session, :used, session.private.used + 1)

  # It was never sent. Its request was written along with this.
  def apply_entry(session, %{type: :call_finished, data: %{outcome: :denied, call_id: id}}) do
    if session.calls[id].tool == "model",
      do: put_private(session, :used, session.private.used - 1),
      else: session
  end

  # One without an ID comes from a plugin.
  def apply_entry(session, %{type: :input_received, data: %{input_id: id}} = entry)
      when id != nil do
    if session.run.started_at == entry.position,
      do: put_private(session, :used, 0),
      else: session
  end

  def apply_entry(session, %{type: :custom, data: %{by: :app, name: "budget_reset"}}),
    do: put_private(session, :used, 0)

  def apply_entry(session, _entry), do: session
end
