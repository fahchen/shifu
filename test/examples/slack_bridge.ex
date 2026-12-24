defmodule Shifu.Examples.SlackBridge do
  @moduledoc """
  Connects a Session to a chat channel.

      plugins: [{SlackBridge, channel: "#dev", slack: MySlack}, DefaultLoop]

  Listening has no end, so a process does it, see
  `Shifu.Examples.SlackBridge.Listener`. Posting an answer has one, so it is a
  call of `"slack_post"`: both that it is to be posted and that it was are on
  the Tape.

  Answers are posted one at a time and in order. The executor returns an error
  only if it is certain that nothing was posted, and then it is tried again, up
  to 3 times. An unknown outcome is not, or the answer might be there twice.
  """

  use Shifu.Plugin

  @max_tries 3

  @impl Shifu.Plugin
  def child_specs(agent, opts),
    do: [{__MODULE__.Listener, agent: agent, slack: opts[:slack], channel: opts[:channel]}]

  # Each answer comes with how often it was tried.
  @impl Shifu.Plugin
  def init_session(session, _opts),
    do: session |> put_private(:queue, []) |> put_private(:sending, nil)

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_requested, data: %{source: __MODULE__}} = entry) do
    [{text, tries} | rest] = session.private.queue

    session
    |> put_private(:queue, rest)
    |> put_private(:sending, {entry.position, text, tries + 1})
  end

  # What isn't posted by now is not posted any more.
  def apply_entry(session, %{type: :stop_requested, data: %{target: :run}}),
    do: put_private(session, :queue, [])

  def apply_entry(session, %{type: :call_finished, data: %{call_id: id} = data}) do
    call = session.calls[id]

    case session.private.sending do
      {^id, text, tries} -> sent(session, call, data.outcome, {text, tries})
      _other -> if answer?(call, data), do: enqueue(session, data.value.text), else: session
    end
  end

  def apply_entry(session, _entry), do: session

  @impl Shifu.Plugin
  def next_step(%{private: %{sending: nil, queue: [{text, _tries} | _rest]}}),
    do: {:propose, [call("slack_post", %{text: text}, wake: false)]}

  def next_step(_session), do: :pass

  defp sent(session, call, outcome, {_text, tries} = answer) do
    session = put_private(session, :sending, nil)
    halted? = call.stopping or stopping?(session)

    if outcome == :error and not halted? and tries < @max_tries,
      do: put_private(session, :queue, [answer | session.private.queue]),
      else: session
  end

  # The last word of the model, which asks for no tool. A model that keeps its
  # answers may still give one after a stop.
  defp answer?(call, data) do
    call.executor == "model" and data.outcome == :ok and data.value.tools == [] and
      not call.stopping
  end

  defp enqueue(session, text),
    do: put_private(session, :queue, Enum.concat(session.private.queue, [{text, 0}]))
end
