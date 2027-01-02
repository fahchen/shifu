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

      :ok = Shifu.append(session, {:budget, id}, Entry.custom_recorded("budget_reset", nil))
      {:ok, ref} = Shifu.push(session, {:user, text}, id: id)

  A request that `Shifu.Plugins.Model` sends again because it failed is still the same call, and
  counts once: no plugin hears of those tries. How many there may be is its `:max_retries`,
  so with the 3 it has by default 50 calls are at most 200 requests.

  What was spent stays spent: it looks at the whole Tape, so a rewind doesn't take
  anything off the count.
  """

  use Shifu.Plugin, on_crash: :fail_run

  alias Shifu.Entry

  @schema NimbleOptions.new!(
            max: [type: :non_neg_integer, required: true, redact: true],
            tools: [type: {:list, :string}, default: ["model"], redact: true]
          )

  @impl Shifu.Plugin
  def init(_thread, opts) do
    opts = NimbleOptions.validate!(opts, @schema)
    # `counted` has the calls that count and have no outcome yet.
    private = %{used: 0, max: opts[:max], tools: opts[:tools], counted: MapSet.new()}
    %{private: private, whole_tape: true}
  end

  @impl Shifu.Plugin
  def check_entry(%{private: private}, %{type: :call_requested, data: %{tool: tool}}) do
    if tool in private.tools and private.used >= private.max,
      do: {:hold, :over_budget},
      else: :ok
  end

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_requested, data: %{tool: tool}} = entry) do
    %{used: used, tools: tools, counted: counted} = session.private

    if tool in tools do
      counted = MapSet.put(counted, Entry.position(entry))
      session |> put_private(:used, used + 1) |> put_private(:counted, counted)
    else
      session
    end
  end

  # Those that were cut off with the Run have no entry of their own.
  def apply_entry(session, %{type: type} = entry) when type in [:run_restarted, :run_finished],
    do: entry |> lost_calls(session) |> Enum.reduce(session, &apply_entry(&2, &1))

  # The call was open where a line goes on from. If something becomes of
  # it, that is another entry.
  def apply_entry(session, %{type: :call_finished, data: %{outcome: :cancelled, value: left}})
      when left in [:forked, :rewound],
      do: session

  def apply_entry(session, %{type: :call_finished, data: %{call_id: call} = data}) do
    %{used: used, counted: counted} = session.private
    # One that was denied was never sent. Its request was written along with this.
    refund = if data.outcome == :denied and call in counted, do: 1, else: 0

    session
    |> put_private(:used, used - refund)
    |> put_private(:counted, MapSet.delete(counted, call))
  end

  def apply_entry(session, %{type: :custom_recorded, data: %{by: :app, name: "budget_reset"}}),
    do: put_private(session, :used, 0)
end
