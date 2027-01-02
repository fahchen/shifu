defmodule Shifu.Examples.Compaction do
  @moduledoc """
  Shortens a conversation that gets too long: a model sums up the older messages,
  and the last ones stay as they are.

      plugins: [
        MyModel,
        {Compaction, summarize: &MyModel.ask/1, keep: 20, max_tokens: 100_000},
        DefaultLoop
      ]

  It decides when, how much and which model. The `Shifu.Plugins.DefaultLoop` replaces the
  messages. This stands before it, to get its turn before the model does.

  ## Options

    * `:summarize` - sends messages to a model, and returns `{:ok, text}` or
      `{:error, reason}`. It gets the older messages, and after them a user who asks
      for the summary. Any model will do, a small one too. Required.
    * `:max_tokens` - how long the conversation may be before the next request to
      the model. 100,000 by default. It goes by what the service counted for the last
      answer, with whichever provider Shifu brings, and an estimate of what came after
      it. Without a count all of it is an estimate, which rather comes out too high.
      Leave room for the next messages and the answer.
    * `:keep` - how many of the last messages stay word for word, 10 by default.
      More of them stay if they belong together, see
      `Shifu.Plugins.DefaultLoop.split_messages/2`, or if the model hasn't seen them yet.
    * `:prompt` - what the user who asks for the summary says

  The next summary includes the one before. All of them are on the Tape, so a restart
  doesn't ask for one again.

  ## If it doesn't work

  A summary that fails is tried three times. Then the conversation stays as it is
  until the next input. The application sees each try as a call of `"compact"`. If it
  stops one, that is the last as well.

  The application can ask for a summary at any time with `compact/0`.
  """

  use Shifu.Plugin

  alias Shifu.Entry
  alias Shifu.Plugins.DefaultLoop

  @tool "compact"
  @tries 3

  # Before every entry.
  @start {"main", 0}

  # A summary costs a request. It has to save a tenth of what is allowed.
  @worth 10

  @prompt """
  Sum up this conversation, for a model that goes on with it and sees nothing else \
  of it. Keep what the user wants, what was decided and why, what was done and what is \
  still to do, and names, paths and numbers word for word. Answer with the summary only.\
  """

  @schema NimbleOptions.new!(
            summarize: [type: {:fun, 1}, required: true, redact: true],
            max_tokens: [type: :pos_integer, default: 100_000, redact: true],
            keep: [type: :non_neg_integer, default: 10, redact: true],
            prompt: [type: :string, default: @prompt, redact: true]
          )

  @doc "An entry that asks for a summary now, however short the conversation is."
  @spec compact() :: Entry.t()
  def compact, do: custom(@tool, nil)

  # Private state:
  #
  #   :seen    position of the last request that the model answered
  #   :from    position of the last summary. What a model counted before is out of date
  #   :upto    what the last summary includes. The next one has to get further, or
  #            a loop that doesn't know summaries would have it write them for ever
  #   :failed  how many tries failed in a row
  #   :asked   whether the application asked for a summary
  @impl Shifu.Plugin
  def init(_thread, opts) do
    opts = opts |> NimbleOptions.validate!(@schema) |> Map.new()
    ask = %{role: :user, content: opts.prompt}

    tool = %Shifu.Tool{
      name: @tool,
      description: "Sums up the older messages of the conversation.",
      output_schema: %{type: "string", minLength: 1},
      run: fn %{upto: upto}, %{session: session} ->
        {old, _rest} = DefaultLoop.split_messages(session, upto)
        opts.summarize.(Enum.concat(old, [ask]))
      end,
      internal: true
    }

    %{
      tools: [tool],
      private: %{
        opts: Map.take(opts, [:max_tokens, :keep]),
        seen: @start,
        from: @start,
        upto: @start,
        failed: 0,
        asked: false
      }
    }
  end

  @impl Shifu.Plugin
  def propose(%{private: private} = session) do
    if private.failed < @tries and not running?(session, @tool) and due?(session),
      do: compact_upto(session, upto(session)),
      else: :pass
  end

  defp compact_upto(session, upto) do
    {old, _rest} = DefaultLoop.split_messages(session, upto)

    if later?(session, upto, session.private.upto) and worth?(session.private, old),
      do: {:ok, [call(@tool, %{upto: upto}, message: false)]},
      else: :pass
  end

  # Right before the loop asks the model, or when the application wants it.
  defp due?(%{private: %{asked: true}}), do: true

  # A Run asks it once, before anything else.
  defp due?(%{run: %{kind: :model}} = session) do
    not busy?(session) and not asked_model?(session) and
      tokens(session) > session.private.opts.max_tokens
  end

  defp due?(_session), do: false

  defp asked_model?(session),
    do: Enum.any?(session.calls, fn {_id, call} -> loop?(call.source) end)

  # A summary of nothing but a summary is none.
  defp worth?(private, old) do
    Enum.any?(old, &(not is_map_key(&1, :summary))) and
      (private.asked or estimate(old) * @worth > private.opts.max_tokens)
  end

  # Without what the model hasn't seen: an input may still be taken back.
  defp upto(%{private: private} = session) do
    messages = messages(session)
    {old, kept} = Enum.split(messages, max(length(messages) - private.opts.keep, 0))

    # Several messages may be of one entry, such as the results of all that a stop ended.
    last =
      for %{position: position} <- old,
          Enum.all?(kept, &later?(session, &1.position, position)),
          reduce: @start do
        last -> if later?(session, position, last), do: position, else: last
      end

    if later?(session, last, private.seen), do: private.seen, else: last
  end

  # Written together with the result, so that no crash gets in between.
  @impl Shifu.Plugin
  def prepare_entry(session, %{type: :call_finished, data: %{outcome: :ok} = data} = entry) do
    me = session.plugin

    case session.calls[data.call_id] do
      %{source: ^me, args: args} ->
        {entry, [DefaultLoop.compacted(args.upto, data.value)]}

      _other ->
        entry
    end
  end

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :input_received}), do: put_private(session, :failed, 0)

  def apply_entry(session, %{type: :custom_recorded, data: %{name: @tool, by: :app}}),
    do: session |> put_private(:asked, true) |> put_private(:failed, 0)

  def apply_entry(session, %{type: :custom_recorded, data: %{name: "compacted"}} = entry) do
    session
    |> put_private(:from, Entry.position(entry))
    |> put_private(:upto, entry.data.data.upto)
    |> put_private(:failed, 0)
    |> put_private(:asked, false)
  end

  # Those that were cut off with the Run have no entry of their own.
  def apply_entry(session, %{type: type} = entry) when type in [:run_restarted, :run_finished],
    do: entry |> lost_calls(session) |> Enum.reduce(session, &apply_entry(&2, &1))

  def apply_entry(session, %{type: :call_finished, data: %{call_id: id, outcome: outcome}}) do
    source = session.calls[id].source

    cond do
      source == session.plugin ->
        put_private(session, :failed, failed(outcome, session.private.failed))

      outcome == :ok and loop?(source) ->
        put_private(session, :seen, id)

      true ->
        session
    end
  end

  # Whatever alias it has.
  defp loop?({DefaultLoop, _alias}), do: true
  defp loop?(source), do: source == DefaultLoop

  defp failed(:ok, failed), do: failed
  # Whoever stopped or denied it doesn't want the next one right away.
  defp failed(outcome, _failed) when outcome in [:cancelled, :denied], do: @tries
  defp failed(_outcome, failed), do: failed + 1

  # What the model counted for its last answer, and an estimate of what came later.
  defp tokens(%{private: private} = session) do
    {later, before} =
      session
      |> messages()
      |> Enum.reverse()
      |> Enum.split_while(&(counted(&1) == nil or not later?(session, &1.position, private.from)))

    Enum.sum(for answer <- Enum.take(before, 1), do: counted(answer)) + estimate(later)
  end

  # Both APIs of OpenAI add it up. Anthropic doesn't, and counts what it had in its cache
  # apart from the rest.
  defp counted(%{role: :assistant, content: %{usage: %{"total_tokens" => count}}}), do: count

  defp counted(%{role: :assistant, content: %{usage: %{"input_tokens" => _count} = usage}}) do
    keys = ~w(input_tokens cache_creation_input_tokens cache_read_input_tokens output_tokens)
    Enum.sum(for key <- keys, do: usage[key] || 0)
  end

  defp counted(_message), do: nil

  # Three bytes for a token. Most text has more, so this rather comes out too high.
  defp estimate(messages),
    do: messages |> Enum.map(&:erlang.external_size/1) |> Enum.sum() |> div(3)

  defp messages(session), do: Map.get(session.assigns, :messages, [])
end
