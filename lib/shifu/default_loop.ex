defmodule Shifu.DefaultLoop do
  @moduledoc """
  The loop Shifu ships with: decides when to ask the model and when a Run is over.

  It is an ordinary plugin that uses nothing but the public contracts, so an
  application can replace it with its own. Configure it last, so that other
  plugins get to propose something first.

      plugins: [MyApp.Approval, {Shifu.DefaultLoop, request: %{model: "large"}}]

  Whenever it is asked for the next step, it does the first of these that
  applies:

    1. create the tool calls the model asked for
    2. wait for the foreground calls of the Run
    3. ask the model, if there is something it has not seen: an input, a result
       or a note that a call moved to the background. This opens a Run if none
       is open.
    4. finish the Run. Background calls go on.

  ## Options

    * `:model` - the options of `Shifu.Model`, such as the service and the
      instructions. The loop then brings the tool `"model"` along. Without it
      another plugin has to.
    * `:request` - the arguments of every model request, such as the name of the
      model. They are written to the Tape, so keep secrets in `:model`. `%{}` by
      default.
    * `:max_failures` - how many requests in a row may fail before the loop
      waits for `retry_model/0`. 3 by default. One that is denied is enough.
    * `:retry_delay` - how many milliseconds to wait after a failed request
      before the next one. 0 by default.

  ## The model

  A model request is a call of the tool `"model"`. It carries only the
  arguments above. The conversation is in `assigns.messages` of the Session the
  tool gets, which is the one from when the request was written. Running the
  same request again therefore sends the same conversation.

  The tool returns an `t:answer/0`. A model has seen whatever came before a
  request that succeeded. There is one request at a time: it can't be moved to
  the background.

  With the `:model` option it is `Shifu.Model`. A tool of your own needs no schema,
  and should say `drop_on_stop: true`, so that a stop ends the request at once.
  Without it, an answer that beats the stop stays in the conversation, but the
  tools it asks for are cancelled.

  The model may ask for the tools in `session.tools`, which are those with a
  schema. Anything else is denied with `:unknown_tool`, and the model sees that.

  ## Conversation

  `assigns.messages` holds every `t:message/0`, oldest first. Other plugins can
  read it, and change it, for instance to shorten a long conversation. It is not
  there before the first message.

  A call that moves to the background has two messages with the same source: a
  note that it is running, and later its result.

  ## Results that don't wake the model

  These are added to the conversation, but the model is not asked because of
  them:

    * calls with `wake: false` in their metadata
    * foreground calls that end while their Run is being stopped
    * background calls that were stopped
  """

  use Shifu.Plugin

  alias Shifu.Entry
  alias Shifu.Model
  alias Shifu.Session
  alias Shifu.Session.Call

  @model "model"
  @retract_input "retract_input"
  @retry_model "retry_model"

  @defaults [request: %{}, max_failures: 3, retry_delay: 0]

  @typedoc """
  What the `"model"` tool returns for a request that succeeded.

  It may have more keys, such as the provider's own IDs of the tool calls. They
  are kept in the conversation.
  """
  @type answer :: %{
          required(:text) => String.t() | nil,
          required(:tools) => [%{required(:name) => String.t(), required(:args) => term()}],
          optional(term()) => term()
        }

  @typedoc """
  One message of the conversation.

  `position` is the entry it comes from. `source` says who asked for a call:
  `{position, index}` is a tool of the answer at that position, counted from 1,
  and a module is a plugin. The model knows nothing of a call it did not ask
  for, so the tool has to describe such a result in words.

  `request` is the call that asked for the answer. Messages that arrived while
  it was running stand before the answer, but the model has not seen them: their
  position is higher than that of the request.
  """
  @type message ::
          %{role: :user, position: Entry.position(), content: term()}
          | %{
              role: :assistant,
              position: Entry.position(),
              request: Entry.call_id(),
              content: answer()
            }
          | %{
              role: :tool,
              position: Entry.position(),
              source: term(),
              name: String.t(),
              content: {:running, note :: term()} | {Entry.outcome(), value :: term()}
            }

  @doc """
  An entry that takes back an input.

  If the model has not seen the input yet, it is removed from the conversation
  and no longer a reason to ask the model. While a request that contains it is
  running, that request decides: the input stays if it succeeds. An input the
  model has seen, or an ID that is not on the Tape, changes nothing.

  The application appends the entry. An input proposed by a plugin has no ID and
  can't be taken back.
  """
  @spec retract_input(term()) :: Entry.t()
  def retract_input(input_id), do: custom(@retract_input, %{input_id: input_id})

  @doc """
  An entry that makes the loop ask the model again after too many failures.

  It also ends the wait between two requests.
  """
  @spec retry_model() :: Entry.t()
  def retry_model, do: custom(@retry_model, nil)

  # Private state:
  #
  #   :todo       calls the model asked for that are not created yet
  #   :news       positions of the entries the model has not seen
  #   :seen       position of the last request that succeeded
  #   :retracted  positions of inputs to remove once no request is running
  #   :failures   how many requests failed in a row
  #   :failed_at  when the last one did
  @impl Shifu.Plugin
  def init(_agent, opts) do
    # State ends up in snapshots, and the options of the model may be secret.
    {model, opts} = Keyword.pop(opts, :model)

    private = %{
      opts: opts |> Keyword.validate!(@defaults) |> Map.new(),
      todo: [],
      news: [],
      seen: 0,
      retracted: [],
      failures: 0,
      failed_at: nil
    }

    if model, do: %{private: private, tools: [Model.tool(model)]}, else: %{private: private}
  end

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :input_received, data: data} = entry) do
    session
    |> say(entry, %{role: :user, content: data.content})
    |> add_news(entry)
  end

  # A denied call gets here too: its request is written along with its outcome.
  def apply_entry(session, %{type: :call_requested, data: %{source: source}}) do
    todo = Enum.reject(session.private.todo, &(&1.data.source == source))
    put_private(session, :todo, todo)
  end

  def apply_entry(session, %{type: :call_deferred, data: data} = entry) do
    session
    |> reply(entry, session.calls[data.call_id], {:running, data.meta[:note]})
    |> add_news(entry)
  end

  def apply_entry(session, %{type: :call_finished, data: data} = entry) do
    call = session.calls[data.call_id]

    if model_request?(call) do
      session
      |> finish_request(call, entry)
      |> remove_retracted()
    else
      session = reply(session, entry, call, {data.outcome, data.value})
      if quiet?(session, call), do: session, else: add_news(session, entry)
    end
  end

  # Whatever came before a stop is no longer a reason to ask the model. That also
  # goes for a stop of the request alone.
  def apply_entry(session, %{type: :stop_requested, data: %{target: target}} = entry) do
    if target == :run or model_request?(session.calls[target]) do
      session
      |> cancel_todo(entry)
      |> put_private(:news, [])
    else
      session
    end
  end

  def apply_entry(session, %{type: :run_finished}), do: put_private(session, :failures, 0)

  def apply_entry(session, %{type: :custom, data: %{name: @retry_model}}),
    do: put_private(session, :failures, 0)

  def apply_entry(session, %{type: :custom, data: %{name: @retract_input, data: %{input_id: id}}}) do
    case session.ids[{:input_received, id}] do
      nil ->
        session

      position ->
        session = put_private(session, :retracted, [position | session.private.retracted])
        if request_running?(session), do: session, else: remove_retracted(session)
    end
  end

  def apply_entry(session, _entry), do: session

  # Not asked while a Run is being stopped: the kernel ends that one.
  @impl Shifu.Plugin
  def propose(%{private: private} = session) do
    cond do
      private.todo != [] -> {:ok, private.todo}
      busy?(session) -> {:wait, :calls}
      private.news != [] -> ask_model(private)
      session.run != nil -> {:ok, [run_finished()]}
      true -> :pass
    end
  end

  # In the background a request would no longer keep the loop from sending the
  # next one.
  @impl Shifu.Plugin
  def check_entry(session, %{type: :call_deferred, data: %{call_id: call_id}}) do
    if model_request?(session.calls[call_id]), do: {:deny, :model_in_background}, else: :ok
  end

  # Tools without a schema are not for the model. A call it asked for is in :todo
  # until it is written, and nobody else's is.
  def check_entry(session, %{type: :call_requested, data: %{tool: tool, source: source}}) do
    asked? = Enum.any?(session.private.todo, &(&1.data.source == source))
    if asked? and not is_map_key(session.tools, tool), do: {:deny, :unknown_tool}, else: :ok
  end

  def check_entry(_session, _entry), do: :ok

  defp ask_model(%{failures: failures, opts: opts} = private) do
    delay = remaining_delay(private)

    cond do
      failures >= opts.max_failures -> {:wait, :model_failed}
      delay > 0 -> {:wait, :retry_delay, after: delay}
      true -> {:ok, [call(@model, opts.request, source: __MODULE__)]}
    end
  end

  defp remaining_delay(%{failures: 0}), do: 0

  # Counted from the entry, so a restart doesn't start the wait again. If the
  # clock was set back, there is no telling how long it has been: don't wait.
  defp remaining_delay(%{failed_at: failed_at, opts: opts}) do
    waited = DateTime.diff(DateTime.utc_now(), failed_at, :millisecond)
    if waited < 0, do: 0, else: opts.retry_delay - waited
  end

  # The model may ask for a tool that is called "model", and other plugins may use
  # it too. Only the source tells whose request it is.
  defp model_request?(%Call{tool: tool, source: source}),
    do: tool == @model and source == __MODULE__

  defp request_running?(%Session{calls: calls}) do
    Enum.any?(calls, fn {_id, call} -> model_request?(call) and call.outcome == nil end)
  end

  defp finish_request(session, call, %{data: %{outcome: :ok} = data} = entry) do
    session =
      session
      |> say(entry, %{role: :assistant, request: data.call_id, content: data.value})
      |> put_private(:seen, data.call_id)
      |> put_private(:news, Enum.filter(session.private.news, &(&1 > data.call_id)))
      |> put_private(:failures, 0)
      |> put_private(:todo, tool_calls(entry))

    if call.stopping, do: cancel_todo(session, entry), else: session
  end

  # Stopping a request is not a failure of the model.
  defp finish_request(session, %Call{stopping: true}, _entry), do: session

  # The same request would be denied again.
  defp finish_request(session, _call, %{data: %{outcome: :denied}} = entry),
    do: count_failures(session, session.private.opts.max_failures, entry)

  defp finish_request(session, _call, entry),
    do: count_failures(session, session.private.failures + 1, entry)

  defp count_failures(session, failures, entry) do
    session
    |> put_private(:failures, failures)
    |> put_private(:failed_at, entry.at)
  end

  defp tool_calls(%{position: position, data: %{value: %{tools: tools}}}) do
    for {tool, index} <- Enum.with_index(tools, 1),
        do: call(tool.name, tool.args, source: {position, index})
  end

  # Models expect a result for every tool they asked for, also for one that never
  # started.
  defp cancel_todo(session, entry) do
    session.private.todo
    |> Enum.reduce(session, &reply(&2, entry, &1.data, {:cancelled, nil}))
    |> put_private(:todo, [])
  end

  defp remove_retracted(%{private: private} = session) do
    unseen = Enum.filter(private.retracted, &(&1 > private.seen))
    messages = Enum.reject(messages(session), &input_at?(&1, unseen))

    session
    |> assign(:messages, messages)
    |> put_private(:news, private.news -- unseen)
    |> put_private(:retracted, [])
  end

  defp input_at?(message, positions),
    do: message[:role] == :user and message[:position] in positions

  # Results that don't wake the model.
  defp quiet?(_session, %Call{meta: %{wake: false}}), do: true
  defp quiet?(_session, %Call{mode: :background, stopping: stopping}), do: stopping
  defp quiet?(session, _call), do: stopping?(session)

  defp reply(session, entry, %{tool: name, source: source}, content),
    do: say(session, entry, %{role: :tool, source: source, name: name, content: content})

  defp messages(session), do: Map.get(session.assigns, :messages, [])

  defp say(session, entry, message) do
    message = Map.put(message, :position, entry.position)
    # Everyone reads the conversation oldest first, and it stays short enough to
    # be sent to a model.
    # credo:disable-for-next-line Credo.Check.Refactor.AppendSingleItem
    assign(session, :messages, messages(session) ++ [message])
  end

  defp add_news(session, entry),
    do: put_private(session, :news, [entry.position | session.private.news])
end
