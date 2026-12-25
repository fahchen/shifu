defmodule Shifu.Examples.Budget do
  @moduledoc """
  Limits how often the model is asked before a person has to agree.

      plugins: [{Budget, max: 50}, MyModel, DefaultLoop]

  The request that would be one too many is held. The application sees it in the
  status of the Session, and appends `"budget_reset"` to go on.

  Nothing else starts the count again, neither a new Run nor an input: a build that
  is over is an input as well, and a model that starts another build each time would
  never get to the limit. If a person is there who writes, the application can take
  that for a yes:

      :ok = Shifu.append(agent, {:budget, id}, Entry.custom("budget_reset", nil))
      :ok = Shifu.send_input(agent, id, text)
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

  def apply_entry(session, %{type: :custom, data: %{by: :app, name: "budget_reset"}}),
    do: put_private(session, :used, 0)

  def apply_entry(session, _entry), do: session
end
