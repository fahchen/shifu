defmodule Shifu.Examples.SlackBridge do
  @moduledoc """
  Connects a Session to a chat channel.

      plugins: [{SlackBridge, channel: "#dev", slack: MySlack}, DefaultLoop]

  Listening has no end, so a process does it, see
  `Shifu.Examples.SlackBridge.Listener`. Posting an answer has one, so it is a
  call of `"slack_post"`: both that it is to be posted and that it was are on
  the Tape. This plugin brings that tool, too.

  Answers are posted one at a time and in order. Where the tool itself says
  `{:not_posted, reason}`, it is tried again, up to 3 times. After anything else,
  such as a crash, a second one might be one too many.
  """

  use Shifu.Plugin

  @max_tries 3

  @schema NimbleOptions.new!(
            slack: [type: :atom, required: true, redact: true],
            channel: [type: :any, required: true, redact: true]
          )

  @impl Shifu.Plugin
  def init(thread, opts) do
    %{slack: slack, channel: channel} = opts |> NimbleOptions.validate!(@schema) |> Map.new()

    post = %Shifu.Tool{
      name: "slack_post",
      input_schema: %{type: "object", required: ["text"]},
      run: fn args, _context -> post(slack, channel, args["text"]) end,
      internal: true
    }

    %{
      tools: [post],
      children: [{__MODULE__.Listener, thread: thread, slack: slack, channel: channel}],
      # Each answer comes with how often it was tried.
      private: %{queue: [], sending: nil}
    }
  end

  @impl Shifu.Plugin
  def apply_entry(%{plugin: me} = session, %{type: :call_requested, data: %{source: me}} = entry) do
    [{text, tries} | rest] = session.private.queue

    session
    |> put_private(:queue, rest)
    |> put_private(:sending, {Shifu.Entry.position(entry), text, tries + 1})
  end

  # What isn't posted by now is not posted any more.
  def apply_entry(session, %{type: :stop_requested, data: %{target: :run}}),
    do: put_private(session, :queue, [])

  # What is still to be posted is posted by the line this one goes on from.
  def apply_entry(session, %{type: :fork_started}),
    do: session |> put_private(:queue, []) |> put_private(:sending, nil)

  # Those that were cut off with the Run have no entry of their own.
  def apply_entry(session, %{type: type} = entry) when type in [:run_restarted, :run_finished],
    do: entry |> lost_calls(session) |> Enum.reduce(session, &apply_entry(&2, &1))

  def apply_entry(session, %{type: :call_finished, data: %{call_id: id} = data}) do
    call = session.calls[id]

    case session.private.sending do
      {^id, text, tries} ->
        sent(session, call, failed?(data), {text, tries})

      _other ->
        if answer?(call, data),
          do: enqueue(session, data.value.text),
          else: session
    end
  end

  # The answer of a fork is for the line that opened it.
  @impl Shifu.Plugin
  def propose(%{line: "main", private: %{sending: nil, queue: [{text, _tries} | _rest]}}),
    do: {:ok, [call("slack_post", %{"text" => text}, wake: false)]}

  def propose(_session), do: :pass

  # Says so in a way that can't be taken for a crash.
  defp post(slack, channel, text) do
    with {:error, reason} <- slack.post(channel, text), do: {:error, {:not_posted, reason}}
  end

  defp failed?(%{outcome: :error, value: {:not_posted, _reason}}), do: true
  defp failed?(_data), do: false

  defp sent(session, call, failed?, {_text, tries} = answer) do
    session = put_private(session, :sending, nil)
    halted? = call.stopping or stopping?(session)

    if failed? and not halted? and tries < @max_tries,
      do: put_private(session, :queue, [answer | session.private.queue]),
      else: session
  end

  # The last word of the model, which asks for no tool. It may still have answered
  # before it was stopped.
  defp answer?(call, data) do
    call.tool == "model" and data.outcome == :ok and data.value.tools == [] and
      not call.stopping
  end

  defp enqueue(session, text),
    do: put_private(session, :queue, Enum.concat(session.private.queue, [{text, 0}]))
end
