defmodule Shifu.Examples.Budget do
  @moduledoc """
  Limits how often the model is asked before a person has to agree.

      plugins: [{Budget, max: 50}, MyModel, DefaultLoop]

  Other tools can count as well, such as the one of `Shifu.Examples.Compaction`, which
  asks a model, too:

      {Budget, max: 50, tools: ["model", "compact"]}

  The request that would be one too many is held. The application sees it in the
  status of the Session, and appends `"budget_reset"` to go on.

  Nothing else starts the count again, neither a new Run nor an input: a build that
  is over is an input as well, and a model that starts another build each time would
  never get to the limit. If a person is there who writes, the application can take
  that for a yes:

      :ok = Shifu.append(agent, {:budget, id}, Entry.custom("budget_reset", nil))
      {:ok, ref} = Shifu.send_input(agent, id, text)
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_agent, opts) do
    tools = Keyword.get(opts, :tools, ["model"])
    %{private: %{used: 0, max: Keyword.fetch!(opts, :max), tools: tools}}
  end

  @impl Shifu.Plugin
  def check_entry(%{private: private}, %{type: :call_requested, data: %{tool: tool}}) do
    if tool in private.tools and private.used >= private.max,
      do: {:hold, :over_budget},
      else: :ok
  end

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_requested, data: %{tool: tool}}),
    do: count(session, tool, 1)

  # It was never sent. Its request was written along with this.
  def apply_entry(session, %{type: :call_finished, data: %{outcome: :denied, call_id: id}}),
    do: count(session, session.calls[id].tool, -1)

  def apply_entry(session, %{type: :custom, data: %{by: :app, name: "budget_reset"}}),
    do: put_private(session, :used, 0)

  defp count(%{private: %{used: used, tools: tools}} = session, tool, number),
    do: if(tool in tools, do: put_private(session, :used, used + number), else: session)
end
