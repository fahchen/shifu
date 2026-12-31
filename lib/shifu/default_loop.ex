defmodule Shifu.DefaultLoop do
  @moduledoc """
  The loop Shifu ships with: decides when to ask the model and when a Run is over.

  It is an ordinary plugin that uses nothing but the public contracts, so an
  application can replace it with its own. Configure it last, so that other
  plugins get to propose something first.

      plugins: [MyApp.Approval, {Shifu.DefaultLoop, model_params: %{model: "large"}}]

  Whenever it is asked for the next step, it does the first of these that
  applies:

    1. create the tool calls the model asked for
    2. wait for the foreground calls of the Run
    3. ask the model, if there is something it has not seen: an input, a result
       or a note that a call moved to the background. This opens a Run if none
       is open.
    4. finish the Run. Background calls go on.

  ## Options

    * `:model_params` - a map sent as is with every model request, such as the
      name of the model and its settings. The loop doesn't check it. It is set
      when the loop starts and stays the same for the Session. It is written to
      the Tape as the arguments of the call, so keep secrets out of it: they go
      in the options of the plugin that brings the tool `"model"`, such as
      `Shifu.Model`. `%{}` by default.
    * `:max_retries` - how often a request that failed is sent again before the
      loop waits for `retry_model/0`. 3 by default. One that is denied, or that the
      tool says is no use, is not sent again, see `t:failure/0`.
    * `:retry_delay` - how many milliseconds to wait after a failed request
      before the next one. It doubles with every further failure in a row. 2,000 by
      default, so 2, 4 and 8 seconds. With 0 it waits only if the tool says so.
    * `:max_retry_delay` - the longest wait in milliseconds. 60,000 by default. It
      doesn't shorten a `:retry_delay` that is longer. If the tool says to wait
      longer than this, the request is not sent again.
    * `:max_repeats` - how often a tool may fail with the same arguments before the
      model is told to do something else. 3 by default.

  ## The model

  A model request is a call of the tool `"model"`. It carries only the
  arguments above. The conversation is in `assigns.messages` of the Session the
  tool gets, which is the one from when the request was written. Running the
  same request again therefore sends the same conversation.

  The tool returns an `t:answer/0`. A model has seen whatever came before a
  request that succeeded. There is one request at a time: it can't be moved to
  the background.

  The loop doesn't bring the tool. A plugin does, usually `Shifu.Model`:

      plugins: [
        MyApp.Files,
        {Shifu.Model, provider: {Shifu.Model.OpenAI, base_url: url}, system: "..."},
        {Shifu.DefaultLoop, model_params: %{model: "qwen3"}}
      ]

  Without one the Session doesn't start, with
  `{:missing_tool, "model", Shifu.DefaultLoop}`. A tool of your own has to be
  `internal: true`, or the model is offered itself, and should use
  `answer_schema/0`. An answer that doesn't fit counts as a failed request. So does one
  with strings as keys, which the schema allows and the loop can't read.

  A request that fails is sent again after a while. A tool that knows better says so
  with a `t:failure/0`. During the wait a stop ends the Run, a new input waits as
  well, and `retry_model/0` sends the request at once. The wait is counted from the
  failure, also if the Session is closed and started again.

  A request that is stopped is cancelled. If the answer was there first, it stays in
  the conversation, but the tools it asks for don't start.

  The model may ask for the tools in `session.tools`, which are those that aren't
  internal. Anything else is denied with `:unknown_tool`, and the model sees that.

  ## Tools that fail

  The model gets to see how every call ended, and decides what to do about it. The
  `note` of the message says in words where part of the work may have been done, so
  that it looks before it tries again.

  If the same tool fails with the same arguments again and again, and nothing else
  succeeds in between, the next one is denied with `{:keeps_failing, times}`. An
  unknown outcome and a result that a plugin denied count as well.

  ## Conversation

  `assigns.messages` holds every `t:message/0`, oldest first. Other plugins can
  read it. It is not there before the first message.

  Setting it with `Shifu.assign/3` replaces the conversation, and `[]` starts a new
  one. Do that between Runs. While a tool runs, the request for it is gone then, and
  models refuse a result without one.

  A call that moves to the background has two messages with the same source: a
  note that it is running, and later its result.

  The result of a call with `message: false` in its metadata is not added. That is
  for what a plugin does behind the scenes, and never wakes the model.

  A conversation that gets too long can be shortened with `compacted/2`, which puts
  a summary in the place of its older messages, and is safe at any time. The loop
  doesn't write one. That is up to a plugin or the application.

  ## Results that don't wake the model

  These are added to the conversation, but the model is not asked because of
  them:

    * calls with `wake: false` in their metadata, and those above. If the model didn't
      ask for such a call, the note that it is in the background doesn't wake it either.
    * foreground calls that end while their Run is being stopped
    * background calls that were stopped
  """

  use Shifu.Plugin, on_crash: :fail_run

  require Logger

  import Shifu.Entry, only: [is_from: 1, is_position: 1]

  alias Shifu.Entry
  alias Shifu.Session
  alias Shifu.Session.Call

  @main "main"
  # Before every entry.
  @start {@main, 0}
  # What a cancelled call says that is open where the line goes on from.
  @left [:forked, :rewound]

  @model "model"
  @retract_input "retract_input"
  @retry_model "retry_model"
  @compacted "compacted"

  @defaults [
    model_params: %{},
    max_retries: 3,
    retry_delay: 2_000,
    max_retry_delay: 60_000,
    max_repeats: 3
  ]

  @answer_schema %{
    type: "object",
    properties: %{
      text: %{type: ["string", "null"]},
      tools: %{
        type: "array",
        items: %{
          type: "object",
          properties: %{name: %{type: "string"}},
          required: ["name", "args"]
        }
      }
    }
  }

  @look_first "Look before you do it again."

  @typedoc """
  What the `"model"` tool returns for a request that succeeded.

  It may leave out `text` or `tools`. The loop fills them in before the answer is
  written, so whoever reads one finds both. It may have more keys, such as the
  provider's own IDs of the tool calls. They are kept in the conversation.
  """
  @type answer :: %{
          optional(:text) => String.t() | nil,
          optional(:tools) => [%{required(:name) => String.t(), required(:args) => term()}],
          optional(term()) => term()
        }

  @typedoc """
  The reason of an error of the `"model"` tool, as in `{:error, reason}`.

  Only the tool knows what went wrong, and only the loop when to ask again. So the
  tool may say in the reason what that means for the same request:

    * `{:no_retry, reason}` - it would fail again, for example because the key is
      wrong. The loop waits for `retry_model/0` at once.
    * `{:retry_after, milliseconds, reason}` - it is no use before that time, for
      example because of a rate limit

  After any other reason the request is sent again, see `:retry_delay`.
  """
  @type failure ::
          {:no_retry, reason :: term()}
          | {:retry_after, non_neg_integer(), reason :: term()}
          | term()

  @typedoc """
  One message of the conversation.

  `position` is where the entry is that it comes from, see `Shifu.Entry`. `source`
  says who asked for a call: `{position, index}` is a tool of the answer at that position, counted from 1,
  `{:app, id}` is the application, and a `t:Shifu.Plugin.id/0` is a plugin. The
  model knows nothing of a call it did not ask for, so the tool has to describe
  such a result in words. `note` explains what `content` means to the model, if
  that needs to be said.

  `request` is the call that asked for the answer. Messages that arrived while
  it was running stand before the answer, but the model has not seen them: they are on
  the same line with a higher number than the request.

  A `summary` stands for all messages up to its position that aren't there any more.
  An answer with `before_summary` is to a request from before that. The model gave it
  with the old messages in view.
  """
  @type message ::
          %{
            required(:role) => :user,
            required(:position) => Entry.position(),
            required(:content) => term(),
            optional(:summary) => true
          }
          | %{
              required(:role) => :assistant,
              required(:position) => Entry.position(),
              required(:request) => Entry.call_id(),
              required(:content) => answer(),
              optional(:before_summary) => true
            }
          | %{
              role: :tool,
              position: Entry.position(),
              source: term(),
              name: String.t(),
              content: {:running, note :: term()} | {Entry.outcome(), value :: term()},
              note: String.t() | nil
            }

  @doc "The output schema for a `\"model\"` tool, see `t:answer/0`."
  @spec answer_schema() :: map()
  def answer_schema, do: @answer_schema

  @doc """
  An entry that takes back an input.

  If the model has not seen the input yet, it is removed from the conversation
  and no longer a reason to ask the model. While a request that contains it is
  running, that request decides: the input stays if it succeeds. An input the
  model has seen, or an ID that is not on the Tape, changes nothing.

  The application appends the entry. One that it built in another form is rejected with
  `{:invalid_data, "retract_input"}`. An input proposed by a plugin has no ID and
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

  @doc """
  An entry that replaces the messages up to a position with a summary of them.

  It can be written at any time, also while the model is being asked. The first
  messages of `split_messages/2` go, and the summary becomes the first message, as
  one of a user. What the model hasn't seen yet stays, too, whether it is in the
  summary or not.

  If there is nothing to replace, it changes nothing. The same goes for a summary
  that ends before the one that is there already. Every entry stays on the Tape.

  One that the application built in another form is rejected with
  `{:invalid_data, "compacted"}`.
  """
  @spec compacted(Entry.from(), String.t()) :: Entry.t()
  def compacted(upto, summary) when is_from(upto) and is_binary(summary),
    do: custom(@compacted, %{upto: upto, summary: summary})

  @doc """
  Splits the conversation into the messages up to a position, which a summary can
  stand for, and those that have to stay.

  An answer and the results of its tools belong together, or a model refuses the
  conversation. So these stay up to that position, too:

    * an answer with a result that came later, and its other results
    * an answer with a tool that still runs in the background
  """
  @spec split_messages(Session.t(), Entry.from()) :: {[message()], [message()]}
  def split_messages(session, upto) do
    messages = messages(session)
    open = for {_id, %Call{outcome: nil} = call} <- session.calls, do: answer_of(call)
    late? = &later?(session, &1.position, upto)
    late = for message <- messages, late?.(message), do: answer_of(message)
    stay = open |> Enum.concat(late) |> MapSet.new() |> MapSet.delete(nil)
    Enum.split_with(messages, &(not late?.(&1) and answer_of(&1) not in stay))
  end

  # The position of the answer that a message or a call belongs to, if any.
  defp answer_of(%{source: {position, _index}}) when is_position(position), do: position
  defp answer_of(%{role: :assistant, position: position}), do: position
  defp answer_of(_other), do: nil

  # Private state:
  #
  #   :todo       calls the model asked for that are not created yet
  #   :news       positions of the entries the model has not seen
  #   :seen       position of the last request that succeeded
  #   :inputs     position of each input that has an ID, by that. `ids` of the Session
  #               has those of its own line only.
  #   :retracted  positions of inputs to remove once no request is running
  #   :failures   how many requests failed in a row
  #   :failed_at  when the last one did
  #   :error      what it ended as
  #   :since      position of the entry that opened the line, if it is a fork
  #   :summed_up  position of the entry that put the summary there
  #   :delay      how many milliseconds to wait from then on
  #   :repeats    how often the model's calls failed, by tool and arguments, since
  #               one succeeded
  @impl Shifu.Plugin
  def init(_thread, opts) do
    private = %{
      opts: opts |> Keyword.validate!(@defaults) |> Map.new(),
      todo: [],
      news: [],
      seen: @start,
      inputs: %{},
      retracted: [],
      failures: 0,
      failed_at: nil,
      error: nil,
      since: @start,
      summed_up: @start,
      delay: 0,
      repeats: %{}
    }

    %{private: private, required_tools: [@model]}
  end

  # The answer of the model has both keys, for everybody who reads it.
  @impl Shifu.Plugin
  def prepare_entry(session, %{type: :call_finished, data: %{outcome: :ok} = data} = entry) do
    if model_request?(session, session.calls[data.call_id]) and is_map(data.value) and
         not Enum.any?(["text", "tools"], &is_map_key(data.value, &1)),
       do: put_in(entry.data.value, Map.merge(%{text: nil, tools: []}, data.value)),
       else: entry
  end

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :input_received, data: data} = entry) do
    session
    |> say(entry, %{role: :user, content: data.content})
    |> note_input(data.input_id, entry)
    |> add_news(entry)
    |> put_private(:repeats, %{})
  end

  # A denied call gets here too: its request is written along with its outcome.
  def apply_entry(session, %{type: :call_requested, data: %{source: source}}) do
    todo = Enum.reject(session.private.todo, &(&1.data.source == source))
    put_private(session, :todo, todo)
  end

  def apply_entry(session, %{type: :call_deferred, data: data} = entry) do
    call = session.calls[data.call_id]

    if hidden?(call) or forked_by_others?(call) do
      session
    else
      session = reply(session, entry, call, {:running, data.meta[:note]})
      if quiet_note?(call), do: session, else: add_news(session, entry)
    end
  end

  def apply_entry(session, %{type: :call_finished, data: data} = entry) do
    call = session.calls[data.call_id]

    cond do
      model_request?(session, call) ->
        session |> finish_request(call, entry) |> remove_retracted()

      hidden?(call) ->
        session

      opened_this_line?(data) ->
        left_behind(session, entry, call)

      true ->
        session = session |> reply(entry, call, {data.outcome, data.value}) |> count_repeats(call)
        if quiet?(session, call), do: session, else: add_news(session, entry)
    end
  end

  # Whatever came before a stop is no longer a reason to ask the model. That also
  # goes for a stop of the request alone.
  def apply_entry(session, %{type: :stop_requested, data: %{target: target}} = entry) do
    if target == :run or model_request?(session, session.calls[target]) do
      session
      |> cancel_todo(entry)
      |> put_private(:news, [])
    else
      session
    end
  end

  # Maybe it goes on from where calls of an answer were still to be created. Those are
  # not wanted any more.
  def apply_entry(session, %{type: :thread_rewound} = entry), do: cancel_todo(session, entry)

  # Nor are they in a fork, and what came before on the path is not of this line.
  def apply_entry(session, %{type: :fork_started} = entry),
    do: session |> cancel_todo(entry) |> put_private(:since, Entry.position(entry))

  # A fork that gives up has nothing left to ask.
  def apply_entry(session, %{type: :run_finished, data: %{reason: :model_failed}}),
    do: session |> put_private(:news, []) |> put_private(:failures, 0)

  def apply_entry(session, %{type: :run_finished}), do: put_private(session, :failures, 0)

  def apply_entry(session, %{type: :custom_recorded, data: %{name: @retry_model}}),
    do: put_private(session, :failures, 0)

  def apply_entry(session, %{
        type: :custom_recorded,
        data: %{name: @retract_input, data: %{input_id: id}}
      }) do
    case session.private.inputs[id] do
      nil ->
        session

      position ->
        session = put_private(session, :retracted, [position | session.private.retracted])
        if request_running?(session), do: session, else: remove_retracted(session)
    end
  end

  def apply_entry(
        session,
        %{
          type: :custom_recorded,
          data: %{name: @compacted, data: %{upto: upto, summary: summary}}
        } =
          entry
      )
      when is_from(upto) and is_binary(summary) do
    seen = session.private.seen
    {old, rest} = split_messages(session, if(later?(session, upto, seen), do: seen, else: upto))

    if old == [] do
      session
    else
      last = old |> Enum.map(& &1.position) |> Enum.reduce(&latest(session, &1, &2))
      message = %{role: :user, position: last, content: summary, summary: true}

      session
      |> assign(:messages, [message | Enum.map(rest, &before_summary/1)])
      |> put_private(:summed_up, Entry.position(entry))
    end
  end

  # Not asked while a Run is being stopped: the kernel ends that one.
  @impl Shifu.Plugin
  def propose(%{private: private} = session) do
    cond do
      private.todo != [] -> {:ok, private.todo}
      busy?(session) -> {:wait, :calls}
      private.news != [] -> ask_model(session)
      session.run != nil -> {:ok, [run_finished(:done, concluded(session))]}
      true -> :pass
    end
  end

  # In the background a request would no longer keep the loop from sending the
  # next one.
  @impl Shifu.Plugin
  def check_entry(%{plugin: me}, %{type: :call_requested, data: data})
      when data.background and data.tool == @model and data.source == me,
      do: {:deny, :model_in_background}

  def check_entry(session, %{type: :call_deferred, data: %{call_id: call_id}}) do
    if model_request?(session, session.calls[call_id]),
      do: {:deny, :model_in_background},
      else: :ok
  end

  # A call the model asked for is in :todo until it is written, and nobody else's is.
  def check_entry(session, %{type: :call_requested, data: %{source: source} = data}) do
    if Enum.any?(session.private.todo, &(&1.data.source == source)),
      do: check_tool(session, data),
      else: :ok
  end

  # One that is wrong does nothing, and somebody has to say so.
  def check_entry(_session, %{type: :custom_recorded, data: %{by: by, name: name, data: data}})
      when name in [@retract_input, @compacted] do
    cond do
      valid?(name, data) -> :ok
      by == :app -> {:deny, {:invalid_data, name}}
      true -> warn(by, name)
    end
  end

  # To deny it is to deny the entry it was added to, which may be an input.
  defp warn(plugin, name) do
    Logger.warning(
      "#{inspect(plugin)} wrote a custom entry #{inspect(name)} that " <>
        "Shifu.DefaultLoop can't read, so it changes nothing"
    )
  end

  defp valid?(@retract_input, %{input_id: _id} = data), do: map_size(data) == 1

  defp valid?(@compacted, %{upto: upto, summary: summary} = data),
    do: map_size(data) == 2 and is_from(upto) and is_binary(summary)

  defp valid?(_name, _data), do: false

  defp check_tool(%{private: private} = session, %{tool: tool, args: args}) do
    failed = Map.get(private.repeats, {tool, args}, 0)

    cond do
      not is_map_key(session.tools, tool) -> {:deny, :unknown_tool}
      failed >= private.opts.max_repeats -> {:deny, {:keeps_failing, failed}}
      true -> :ok
    end
  end

  defp ask_model(%{plugin: me, private: private} = session) do
    %{failures: failures, opts: opts} = private

    if failures > opts.max_retries do
      give_up(session)
    else
      case remaining_delay(private) do
        delay when delay > 0 -> {:wait, :retry_delay, after: delay}
        _over -> {:ok, [call(@model, opts.model_params, source: me)]}
      end
    end
  end

  # Nobody can have a fork try again once nothing else goes on in it, so it ends.
  defp give_up(%{line: @main}), do: {:wait, :model_failed}

  defp give_up(session),
    do: {:ok, [run_finished(:model_failed, %{error: session.private.error})]}

  # What a fork says to the line that opened it: its last answer.
  defp concluded(%{line: @main}), do: %{}

  defp concluded(%{private: %{since: since}} = session) do
    answer =
      session
      |> messages()
      |> Enum.filter(&(&1.role == :assistant and later?(session, &1.position, since)))
      |> List.last()

    if answer, do: %{conclusion: answer.content.text}, else: %{}
  end

  defp remaining_delay(%{failures: 0}), do: 0

  # Counted from the entry, so a restart doesn't start the wait again. If the
  # clock was set back, there is no telling how long it has been: don't wait.
  defp remaining_delay(%{failed_at: failed_at, delay: delay}) do
    waited = DateTime.diff(DateTime.utc_now(), failed_at, :millisecond)
    if waited < 0, do: 0, else: delay - waited
  end

  # The model may ask for a tool that is called "model", and other plugins may use
  # it too. Only the source tells whose request it is.
  defp model_request?(%{plugin: me}, %Call{tool: tool, source: source}),
    do: tool == @model and source == me

  defp request_running?(%Session{calls: calls} = session) do
    Enum.any?(calls, fn {_id, call} -> model_request?(session, call) and call.outcome == nil end)
  end

  defp finish_request(session, call, %{data: data} = entry) do
    cond do
      data.outcome == :ok and answer?(data.value) ->
        answered(session, call, entry)

      # Stopping a request is not a failure of the model, and nor is going back to
      # where one was open.
      call.stopping or data.value in @left ->
        session

      true ->
        session
        |> put_private(:error, data.value)
        |> count_failure(wait(data, session.private.opts), entry)
    end
  end

  # How long the tool or the loop itself says to wait at least, or that it is no use.
  # The same request would be denied again.
  defp wait(%{outcome: :denied}, _opts), do: :no_retry
  defp wait(%{outcome: :error, value: {:no_retry, _reason}}, _opts), do: :no_retry

  defp wait(%{outcome: :error, value: {:retry_after, ms, _reason}}, opts) when is_integer(ms),
    do: if(ms > opts.max_retry_delay, do: :no_retry, else: ms)

  defp wait(_data, _opts), do: 0

  # Without the schema, anything may come back.
  defp answer?(%{text: text, tools: tools})
       when (is_binary(text) or is_nil(text)) and is_list(tools),
       do: Enum.all?(tools, &tool_call?/1)

  defp answer?(_other), do: false

  defp tool_call?(%{name: name, args: _args}), do: is_binary(name)
  defp tool_call?(_other), do: false

  defp answered(session, call, %{data: data} = entry) do
    request = data.call_id
    message = %{role: :assistant, request: request, content: data.value}
    summed_up? = later?(session, session.private.summed_up, request)

    session =
      session
      |> say(entry, if(summed_up?, do: before_summary(message), else: message))
      |> put_private(:seen, request)
      |> put_private(:news, Enum.filter(session.private.news, &later?(session, &1, request)))
      |> put_private(:failures, 0)
      |> put_private(:todo, tool_calls(entry))

    if call.stopping, do: cancel_todo(session, entry), else: session
  end

  defp before_summary(%{role: :assistant} = answer), do: Map.put(answer, :before_summary, true)
  defp before_summary(message), do: message

  defp latest(session, one, other), do: if(later?(session, one, other), do: one, else: other)

  defp count_failure(session, :no_retry, _entry),
    do: put_private(session, :failures, session.private.opts.max_retries + 1)

  defp count_failure(%{private: %{opts: opts}} = session, wait, entry) do
    failures = session.private.failures + 1
    longest = max(opts.retry_delay, opts.max_retry_delay)
    delay = min(opts.retry_delay * Integer.pow(2, failures - 1), longest)

    session
    |> put_private(:failures, failures)
    |> put_private(:failed_at, entry.written_at)
    |> put_private(:delay, max(delay, wait))
  end

  # The position of an answer: the model asked for it. Plugins may use pairs, too.
  defp count_repeats(session, %Call{source: {position, _index}} = call)
       when is_position(position) do
    repeats = session.private.repeats

    case call.outcome do
      :ok ->
        put_private(session, :repeats, %{})

      failed when failed in [:error, :unknown, :result_denied] ->
        repeats = Map.update(repeats, {call.tool, call.args}, 1, &(&1 + 1))
        put_private(session, :repeats, repeats)

      _denied_or_stopped ->
        session
    end
  end

  defp count_repeats(session, _call), do: session

  defp tool_calls(%{data: %{value: %{tools: tools}}} = entry) do
    for {tool, index} <- Enum.with_index(tools, 1),
        do: call(tool.name, tool.args, source: {Entry.position(entry), index})
  end

  # Models expect a result for every tool they asked for, also for one that never
  # started.
  defp cancel_todo(session, entry) do
    session.private.todo
    |> Enum.reduce(session, &reply(&2, entry, &1.data, {:cancelled, nil}, "It never started."))
    |> put_private(:todo, [])
  end

  defp remove_retracted(%{private: private} = session) do
    unseen = Enum.filter(private.retracted, &later?(session, &1, private.seen))
    messages = Enum.reject(messages(session), &input_at?(&1, unseen))

    session
    |> assign(:messages, messages)
    |> put_private(:news, private.news -- unseen)
    |> put_private(:retracted, [])
  end

  defp input_at?(message, positions),
    do: message[:role] == :user and message[:position] in positions

  # The model hasn't asked for it, so it only hears how it ended.
  defp forked_by_others?(call), do: call.fork and not asked_by_model?(call)

  # A fork cancels what is open where it goes on from, the call that opened it too.
  defp opened_this_line?(data), do: data.outcome == :cancelled and data.value in @left

  # The model has to hear of a call of its own that it still waits for. It is no
  # reason to ask the model: what the fork is told comes next.
  defp left_behind(session, entry, call) do
    if asked_by_model?(call) and call.mode == :foreground,
      do: reply(session, entry, call, {:cancelled, entry.data.value}),
      else: session
  end

  # A tool the model asked for needs its result, whatever a plugin did to its
  # metadata.
  defp hidden?(call), do: call.meta[:message] == false and not asked_by_model?(call)

  # The model goes on as soon as it hears that its own call is in the background.
  defp quiet_note?(call), do: call.meta[:wake] == false and not asked_by_model?(call)

  defp asked_by_model?(%Call{source: {position, _index}}), do: is_position(position)
  defp asked_by_model?(_call), do: false

  # Results that don't wake the model.
  defp quiet?(_session, %Call{meta: %{wake: false}}), do: true
  defp quiet?(_session, %Call{mode: :background, stopping: stopping}), do: stopping
  defp quiet?(session, _call), do: stopping?(session)

  defp reply(session, entry, call, content),
    do: reply(session, entry, call, content, note(content))

  defp reply(session, entry, %{tool: name, source: source}, content, note) do
    message = %{role: :tool, source: source, name: name, content: content, note: note}
    say(session, entry, message)
  end

  defp note({:running, _note}), do: "It goes on in the background. Its result comes later."

  defp note({:error, {:exit, _why}}),
    do: "It broke, and part of it may have been done. #{@look_first}"

  defp note({:error, :timeout}),
    do: "It took too long and was ended. Part of it may have been done. #{@look_first}"

  defp note({:error, {:invalid_output, _errors, _returned}}),
    do: "It ran, but what it returned isn't as expected. It may have been done. #{@look_first}"

  defp note({:result_denied, %{was: :ok}}), do: "It was done, but its result can't be shown."

  defp note({:result_denied, %{was: :error}}),
    do: "It failed, and why can't be shown. Part of it may have been done. #{@look_first}"

  defp note({:unknown, _reason}), do: "Nobody knows whether it was done. #{@look_first}"

  defp note({:cancelled, left}) when left in @left,
    do: "It isn't part of this conversation any more, and its result doesn't come here."

  defp note({:cancelled, _none}), do: "It was stopped. Part of it may have been done."

  defp note({:denied, {:keeps_failing, times}}) do
    "The last #{times} calls with these arguments failed, ended unknown or had their " <>
      "result refused, see above. It wasn't called again. Do something else, or ask the user."
  end

  defp note(_clear), do: nil

  defp messages(session), do: Map.get(session.assigns, :messages, [])

  defp say(session, entry, message) do
    message = Map.put(message, :position, Entry.position(entry))
    # Everyone reads the conversation oldest first, and it stays short enough to
    # be sent to a model.
    # credo:disable-for-next-line Credo.Check.Refactor.AppendSingleItem
    assign(session, :messages, messages(session) ++ [message])
  end

  defp add_news(session, entry),
    do: put_private(session, :news, [Entry.position(entry) | session.private.news])

  # To find it again when the application takes it back.
  defp note_input(session, nil, _entry), do: session

  defp note_input(session, id, entry) do
    inputs = Map.put(session.private.inputs, id, Entry.position(entry))
    put_private(session, :inputs, inputs)
  end
end
