defmodule Shifu.DefaultLoop do
  @moduledoc """
  The loop Shifu ships with: decides when to ask the model and when a Run is over.

  It is an ordinary plugin that uses nothing but the public contracts, so an
  application can replace it with its own. Configure it last, so that other
  plugins get to propose something first.

      plugins: [MyApp.Approval, {Shifu.DefaultLoop, request: %{model: "large"}}]

  Whenever it is asked for the next step, it does the first of these that
  applies:

    1. wait for the foreground calls of the Run
    2. ask the model, if there is an input it has not seen. This opens a Run if
       none is open.
    3. finish the Run

  ## Options

    * `:request` - the arguments of every model request, such as the name of the
      model. They are written to the Tape, so keep secrets in the options of the
      executor. `%{}` by default.
    * `:max_failures` - how many requests in a row may fail before the loop
      waits for `retry_model/0`. 3 by default.
    * `:retry_delay` - how many milliseconds to wait after a failed request
      before the next one. 0 by default.

  ## The model

  A model request is a call of the executor `"model"`. It carries only the
  arguments above. The conversation is in `assigns.messages` of the Session the
  executor gets, which is the one from when the request was written. Running the
  same request again therefore sends the same conversation.

  The executor returns an `t:answer/0`. A model has seen whatever came before a
  request that succeeded.

  ## Conversation

  `assigns.messages` holds every `t:message/0`, oldest first. Other plugins can
  read it, and change it, for instance to shorten a long conversation.
  """

  use Shifu.Plugin

  alias Shifu.Entry
  alias Shifu.Session.Call

  @model "model"
  @retry_model "retry_model"

  @defaults [request: %{}, max_failures: 3, retry_delay: 0]

  @typedoc """
  What the `"model"` executor returns for a request that succeeded.

  It may have more keys, such as the provider's own IDs of the tool calls. They
  are kept in the conversation.
  """
  @type answer :: %{
          required(:text) => String.t() | nil,
          required(:tools) => [%{required(:name) => String.t(), required(:args) => term()}],
          optional(term()) => term()
        }

  @typedoc """
  One message of the conversation. `position` is the entry it comes from.
  """
  @type message ::
          %{role: :user, position: Entry.position(), content: term()}
          | %{role: :assistant, position: Entry.position(), content: answer()}

  @doc """
  An entry that makes the loop ask the model again after too many failures.

  It also ends the wait between two requests.
  """
  @spec retry_model() :: Entry.t()
  def retry_model, do: custom(@retry_model, nil)

  # Private state:
  #
  #   news       positions of the entries the model has not seen
  #   failures   how many requests failed in a row
  #   failed_at  when the last one did
  @impl Shifu.Plugin
  def init_session(session, opts) do
    opts = Keyword.validate!(opts, @defaults)

    session
    |> assign(:messages, [])
    |> put_private(:opts, Map.new(opts))
    |> put_private(:news, [])
    |> put_private(:failures, 0)
    |> put_private(:failed_at, nil)
  end

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :input_received, data: data} = entry) do
    session
    |> say(entry, %{role: :user, content: data.content})
    |> add_news(entry)
  end

  def apply_entry(session, %{type: :call_finished, data: data} = entry) do
    call = session.calls[data.call_id]

    if model_request?(call), do: finish_request(session, call, entry), else: session
  end

  def apply_entry(session, %{type: :run_finished}), do: put_private(session, :failures, 0)

  def apply_entry(session, %{type: :custom, data: %{name: @retry_model}}),
    do: put_private(session, :failures, 0)

  def apply_entry(session, _entry), do: session

  # The kernel ends a Run that is being stopped.
  @impl Shifu.Plugin
  def next_step(%{run: %{stopping: true}}), do: :pass

  def next_step(%{private: private} = session) do
    cond do
      busy?(session) -> {:wait, :calls}
      private.news != [] -> ask_model(private)
      session.run != nil -> {:propose, [run_finished()]}
      true -> :pass
    end
  end

  defp ask_model(%{failures: failures, opts: opts} = private) do
    delay = remaining_delay(private)

    cond do
      failures >= opts.max_failures -> {:wait, :model_failed}
      delay > 0 -> {:wait, :retry_delay, after: delay}
      true -> {:propose, [call(@model, opts.request, source: __MODULE__)]}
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
  # the executor too. Only the source tells whose request it is.
  defp model_request?(%Call{executor: executor, source: source}),
    do: executor == @model and source == __MODULE__

  defp finish_request(session, _call, %{data: %{outcome: :ok} = data} = entry) do
    session
    |> say(entry, %{role: :assistant, content: data.value})
    |> put_private(:news, Enum.filter(session.private.news, &(&1 > data.call_id)))
    |> put_private(:failures, 0)
  end

  defp finish_request(session, _call, entry) do
    session
    |> put_private(:failures, session.private.failures + 1)
    |> put_private(:failed_at, entry.at)
  end

  defp say(%{assigns: %{messages: messages}} = session, entry, message) do
    message = Map.put(message, :position, entry.position)
    # Everyone reads the conversation oldest first, and it stays short enough to
    # be sent to a model.
    # credo:disable-for-next-line Credo.Check.Refactor.AppendSingleItem
    assign(session, :messages, messages ++ [message])
  end

  defp add_news(session, entry),
    do: put_private(session, :news, [entry.position | session.private.news])
end
