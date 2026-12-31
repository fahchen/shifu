defmodule Shifu.Tool.Context do
  @moduledoc """
  What a tool knows about the call it works on.

    * `session_id` and `call_id` - identify the call. `call_id` is the position of its
      request, so alone it is only unique within its Session.
    * `line` - the line the call is on
    * `thread` - the name of that line, for what goes on after the call
    * `session` - the Session as of the call's request, without `private`
    * `emit` - shows a piece of output while the tool is still working, see below

  Keys and other secrets belong into the function of the tool, never into the
  arguments: those are written to the Tape.

  ## Output while it works

  `emit` is for people who watch: the lines of a test run, or an answer word by
  word. Whoever has subscribed to the Session gets the notice
  `{:output, call_id, piece}`.

  A piece is never written to the Tape, also not when the call breaks, takes too
  long or is stopped, and it may get lost. The model doesn't see it. Plugins don't
  either, so one that takes secrets out of results can't take them out of here.

  `emit` returns once the piece is on its way to whoever follows, so a tool can't
  produce more than the Session gets rid of. A chatty one had better collect some lines
  for each piece.

  A piece that arrives when the call isn't running any more is dropped. So nobody
  gets one after the entry with the outcome, whoever sends it. If the call is tried again,
  the notice `{:retrying, call_id, reason}` says that the pieces so far don't count any
  more, and none of that try comes after it.

  What has to stay belongs into the result. There are two ways to keep what there is
  of a call that doesn't get to its end:

    * the tool gives itself less time than its `timeout`, and returns
      `{:error, output}` with what it has so far
    * the application keeps the pieces it gets
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Session

  typed_structor do
    field :session_id, String.t(), enforce: true
    field :call_id, Entry.call_id(), enforce: true
    field :line, Entry.line(), enforce: true
    field :thread, Shifu.thread(), enforce: true
    field :session, Session.t(), enforce: true
    field :emit, (term() -> :ok), enforce: true
  end

  @doc """
  A key that names this call across all Sessions.

  A service that gets it can recognize a request that is sent twice, and a job that
  goes on there can be found by it.
  """
  @spec idempotency_key(t()) :: String.t()
  def idempotency_key(%__MODULE__{} = context),
    do: idempotency_key(context.session_id, context.call_id)

  @doc """
  The same key, for who only knows of the call from the Tape.

      iex> Shifu.Tool.Context.idempotency_key("s_1", {"main", 7})
      "s_1:main:7"
      iex> Shifu.Tool.Context.idempotency_key("s_1", {"3/5", 7})
      "s_1:3/5:7"
  """
  @spec idempotency_key(String.t(), Entry.call_id()) :: String.t()
  def idempotency_key(session_id, {line, number}), do: "#{session_id}:#{line}:#{number}"
end
