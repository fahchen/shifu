defmodule Shifu.Plugins.DefaultLoop do
  @moduledoc """
  The loop Shifu ships with: decides when to ask the model.

  It is an ordinary plugin that uses nothing but the public contracts, so an
  application can replace it with its own. Configure it last, so that other
  plugins get to propose something first.

      plugins: [MyApp.Approval, {Shifu.Plugins.DefaultLoop, model_params: %{model: "large"}}]

  A Run asks the model at most once. So to read a file and to answer takes two:

      Run 1   ask the model, which wants to read a file; read it
      Run 2   ask the model with the content; it answers

  In a Run it does the first of these that applies:

    1. create the tool calls the model asked for
    2. wait for the foreground calls of the Run
    3. have the Run fail if its request to the model has
    4. ask the model, if the Run is there for that and hasn't, and there is something the
       model has not seen: an input, a result or a note that a call moved to the
       background
    5. pass, which ends the Run. Background calls go on.

  Without a Run it opens the next one if there is something the model has not seen.

  ## Options

    * `:model_params` - a map sent as is with every model request, such as the
      name of the model and its settings. The loop doesn't check what is in it. It is set
      when the loop starts and stays the same for the Session. It is written to
      the Tape as the arguments of the call, so keep secrets out of it: they go
      in the options of the plugin that brings the tool `"model"`, such as
      `Shifu.Plugins.Model`. `%{}` by default.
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

  The loop doesn't bring the tool. A plugin does, usually `Shifu.Plugins.Model`:

      plugins: [
        MyApp.Files,
        {Shifu.Plugins.Model, provider: {Shifu.Plugins.Model.OpenAI, base_url: url}, system: "..."},
        {Shifu.Plugins.DefaultLoop, model_params: %{model: "qwen3"}}
      ]

  Without one the Session doesn't start, with
  `{:missing_tool, "model", Shifu.Plugins.DefaultLoop}`. A tool of your own has to be
  `internal: true`, or the model is offered itself, and should use
  `answer_schema/0`. An answer that doesn't fit counts as a failed request. So does one
  with strings as keys, which the schema allows and the loop can't read.

  How often a request is tried is up to the tool, see `Shifu.Plugins.Model`, and "Trying again" in
  `Shifu.Tool` for one of your own. The loop hears only of the outcome. If that is a
  failure, it doesn't ask again: the Run ends as `:failed`, with `{:model_failed, value}` as
  the reason. The next input has the model asked again, and so does `retry_model/0`. A fork
  ends with that failure.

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
  one. Do that while the line is idle. While a tool runs, the request for it is gone then, and
  models refuse a result without one.

  `assigns.conclusion` is the text of the last answer of the line, `nil` before the first.
  A fork reports it once it is idle.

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

    * calls of the application, unless they have `wake: true` in their metadata
    * calls with `wake: false` in their metadata, and those above. If the model didn't
      ask for such a call, the note that it is in the background doesn't wake it either.
    * foreground calls of a Run that is stopped or fails. What came in during that Run and
      the model hasn't been asked about is a reason for the next one.
    * background calls that were stopped, or cut off by a restart
    * what a fork has concluded with after somebody else told it something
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
  @retry_model "retry_model"
  @compacted "compacted"

  @schema NimbleOptions.new!(
            model_params: [
              type: {:custom, __MODULE__, :model_params, []},
              default: %{},
              redact: true
            ],
            max_repeats: [type: :non_neg_integer, default: 3, redact: true]
          )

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
  An entry that makes the loop ask the model again after a Run has failed. After any other
  Run it changes nothing.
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
  #   :news       what the model has not seen: the position of each entry, and whether
  #               it is an input, or an outcome or note, which only wakes the model if its
  #               Run ends by itself
  #   :seen       position of the last request that succeeded
  #   :taken      up to where the inputs are what this Run is about: the position of the
  #               request, or of a stop before that, `nil` until then. The start of the Tape
  #               if it is about none.
  #   :failed     why the last Run fails or has failed, in a tuple
  #   :summed_up  position of the entry that put the summary there
  #   :repeats    how often the model's calls failed, by tool and arguments, since
  #               one succeeded
  @impl Shifu.Plugin
  def init(_thread, opts) do
    opts =
      case NimbleOptions.validate(opts, @schema) do
        {:ok, opts} -> Map.new(opts)
        {:error, error} -> raise ArgumentError, Exception.message(error)
      end

    private = %{
      opts: opts,
      todo: [],
      news: [],
      seen: @start,
      taken: nil,
      failed: nil,
      summed_up: @start,
      repeats: %{}
    }

    %{private: private, required_tools: [@model]}
  end

  @doc false
  @spec model_params(term()) :: {:ok, map()} | {:error, String.t()}
  def model_params(params) when is_map(params), do: {:ok, params}
  def model_params(_params), do: {:error, "expected a map"}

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
    |> say(entry, %{role: :user, content: said(data)})
    |> add_news(entry, :input)
    |> put_private(:repeats, %{})
  end

  def apply_entry(session, %{type: :run_started, data: %{kind: kind}}) do
    # One that never asks the model leaves all inputs to the next Run.
    taken = if kind == :call, do: @start
    session |> put_private(:taken, taken) |> put_private(:failed, nil)
  end

  # Somebody else has had a fork do something. The line of the fork has its own.
  def apply_entry(session, %{type: :fork_reported, data: %{at: {fork, _number}} = data} = entry) do
    content = {data.outcome, data.value}

    note =
      "A fork of yours was told something by somebody else. #{note(content, data.meta, fork)}"

    message = %{role: :tool, source: {:fork, fork}, name: "fork", content: content, note: note}
    say(session, entry, message)
  end

  def apply_entry(session, %{type: :run_restarted} = entry), do: lost(session, entry)

  # Models expect a result for every tool they asked for, also for one that is not wanted
  # any more.
  def apply_entry(session, %{type: :run_finished, data: %{status: :completed}}), do: session

  def apply_entry(session, %{type: :run_finished, data: data} = entry) do
    failed = if data.status == :failed, do: {data.reason}

    session
    |> lost(entry)
    |> cancel_todo(entry)
    |> forget(session.private.taken)
    |> put_private(:failed, failed)
  end

  # A denied call gets here too: its request is written along with its outcome.
  def apply_entry(session, %{type: :call_requested, data: %{source: source} = data} = entry) do
    todo = Enum.reject(session.private.todo, &(&1.data.source == source))
    session = put_private(session, :todo, todo)

    if data.tool == @model and source == session.plugin,
      do: put_private(session, :taken, Entry.position(entry)),
      else: session
  end

  def apply_entry(session, %{type: :call_deferred, data: data} = entry) do
    call = session.calls[data.call_id]

    if hidden?(call) or forked_by_others?(call) or knows?(session, call, data.meta) do
      session
    else
      session = reply(session, entry, call, {:running, data.meta[:note]})
      if quiet_note?(call), do: session, else: add_news(session, entry, :outcome)
    end
  end

  def apply_entry(session, %{type: :call_finished, data: data} = entry) do
    call = session.calls[data.call_id]

    cond do
      model_request?(session, call) ->
        finish_request(session, call, entry)

      hidden?(call) ->
        session

      opened_this_line?(data) ->
        left_behind(session, entry, call)

      true ->
        session = session |> reply(entry, call, {data.outcome, data.value}) |> count_repeats(call)
        if quiet?(call, data.value), do: session, else: add_news(session, entry, :outcome)
    end
  end

  # What the Run was about is no longer a reason to ask the model once it has ended.
  def apply_entry(%{run: nil} = session, %{type: :stop_requested, data: %{target: :run}} = entry),
    do: session |> cancel_todo(entry) |> forget(@start)

  def apply_entry(session, %{type: :stop_requested, data: %{target: :run}} = entry),
    do: put_private(session, :taken, session.private.taken || Entry.position(entry))

  # Nor is it once the request alone is stopped.
  def apply_entry(session, %{type: :stop_requested, data: %{target: target}}) do
    if model_request?(session, session.calls[target]),
      do: forget(session, session.private.taken),
      else: session
  end

  # Maybe it goes on from where calls of an answer were still to be created. Those are
  # not wanted any more, and what the line is told next is the only reason to ask the model.
  def apply_entry(session, %{type: :thread_rewound} = entry), do: go_on(session, entry)

  # What was concluded before on the path is not of this line.
  def apply_entry(session, %{type: :fork_started} = entry),
    do: session |> go_on(entry) |> assign(:conclusion, nil)

  def apply_entry(
        %{private: %{failed: {_reason}}} = session,
        %{type: :custom_recorded, data: %{name: @retry_model}} = entry
      ),
      do: add_news(session, entry, :input)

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

  # What was cut off with the Run has no entry of its own.
  defp lost(session, entry),
    do: entry |> lost_calls(session) |> Enum.reduce(session, &apply_entry(&2, &1))

  # Where it comes from, unless that is somebody who talks to the model. A plugin that wants
  # it to read another way changes it before.
  defp said(%{source: source, content: text})
       when is_binary(source) and is_binary(text) and source not in ["user", "parent", "rewind"],
       do: "From #{source}: #{text}"

  defp said(%{content: content}), do: content

  @impl Shifu.Plugin
  def propose(%{run: nil, private: private}), do: if(private.news == [], do: :pass, else: :run)

  def propose(%{private: private, plugin: me} = session) do
    cond do
      private.todo != [] -> {:ok, private.todo}
      busy?(session) -> {:wait, :calls}
      private.failed != nil -> {:fail, elem(private.failed, 0)}
      asks?(session) -> {:ok, [call(@model, private.opts.model_params, source: me)]}
      true -> :pass
    end
  end

  defp asks?(%{run: %{kind: kind}, private: %{taken: taken, news: news}}),
    do: kind == :model and taken == nil and news != []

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
      when name == @compacted do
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
        "Shifu.Plugins.DefaultLoop can't read, so it changes nothing"
    )
  end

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

  # The model may ask for a tool that is called "model", and other plugins may use
  # it too. Only the source tells whose request it is.
  defp model_request?(%{plugin: me}, %Call{tool: tool, source: source}),
    do: tool == @model and source == me

  defp finish_request(session, call, %{data: data} = entry) do
    cond do
      data.outcome == :ok and answer?(data.value) ->
        answered(session, call, entry)

      # Stopping a request is not a failure of the model, and nor is going back to
      # where one was open.
      call.stopping or data.outcome == :cancelled ->
        session

      true ->
        put_private(session, :failed, {{:model_failed, data.value}})
    end
  end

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
      |> assign(:conclusion, data.value.text)
      |> put_private(:news, later_news(session, request))
      |> put_private(:todo, tool_calls(entry))

    # The end of the Run does that if all of it is being stopped.
    if call.stopping and not stopping?(session), do: cancel_todo(session, entry), else: session
  end

  defp before_summary(%{role: :assistant} = answer), do: Map.put(answer, :before_summary, true)
  defp before_summary(message), do: message

  defp latest(session, one, other), do: if(later?(session, one, other), do: one, else: other)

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

  defp later_news(session, position),
    do: Enum.filter(session.private.news, fn {at, _what} -> later?(session, at, position) end)

  # The Run of a request that wasn't answered is over. What came in after the request, or in a
  # Run that was never to make one, is left for the next Run.
  defp forget(session, nil), do: put_private(session, :news, [])

  defp forget(session, taken) do
    inputs = session |> later_news(taken) |> Enum.filter(&match?({_at, :input}, &1))
    put_private(session, :news, inputs)
  end

  defp go_on(session, entry), do: session |> cancel_todo(entry) |> put_private(:news, [])

  defp cancel_todo(session, entry) do
    session.private.todo
    |> Enum.reduce(session, &reply(&2, entry, &1.data, {:cancelled, nil}, "It never started."))
    |> put_private(:todo, [])
  end

  # The model hasn't asked for it, so it only hears how it ended.
  defp forked_by_others?(call), do: call.fork != false and not asked_by_model?(call)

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
  defp hidden?(%Call{source: {:call, _holder}}), do: true
  defp hidden?(call), do: call.meta[:message] == false and not asked_by_model?(call)

  # It was in the background before, and there is nothing new to say about it.
  defp knows?(session, %{source: source}, meta) do
    told? = &match?(%{role: :tool, source: ^source, content: {:running, _note}}, &1)
    meta[:note] == nil and Enum.any?(messages(session), told?)
  end

  # The model goes on as soon as it hears that its own call is in the background.
  defp quiet_note?(call), do: not wakes?(call) and not asked_by_model?(call)

  defp asked_by_model?(%Call{source: {position, _index}}), do: is_position(position)
  defp asked_by_model?(_call), do: false

  # Results that don't wake the model.
  defp quiet?(%Call{mode: :background, stopping: true}, _value), do: true
  # Or every restart would cost a request.
  defp quiet?(%Call{mode: :background, outcome: :unknown}, :restarted), do: true
  defp quiet?(call, _value), do: not wakes?(call)

  # Whoever asked for it is told. For a call of the application that is the application.
  defp wakes?(%Call{source: {:app, _id}, meta: meta}), do: meta[:wake] == true
  defp wakes?(%Call{meta: meta}), do: meta[:wake] != false

  defp reply(session, entry, call, content) do
    meta = entry.data.meta
    reply(session, entry, call, content, note(content, meta, meta[:fork]))
  end

  defp reply(session, entry, %{tool: name, source: source}, content, note) do
    message = %{role: :tool, source: source, name: name, content: content, note: note}
    say(session, entry, message)
  end

  # It needs the line to have the fork go on.
  defp note(content, meta, fork) do
    lost = meta[:lost]
    line = if fork, do: "This is from the fork on line #{inspect(fork)}."

    warning =
      if is_list(lost) and lost != [],
        do: "Background calls lost on restart: #{inspect(lost)}. #{@look_first}"

    case Enum.reject([note(content), line, warning], &is_nil/1) do
      [] -> nil
      notes -> Enum.join(notes, " ")
    end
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

  defp add_news(session, entry, what),
    do: put_private(session, :news, [{Entry.position(entry), what} | session.private.news])
end
