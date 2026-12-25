defmodule Shifu.Tool.Context do
  @moduledoc """
  What a tool knows about the call it works on.

    * `session_id` and `call_id` - identify the call. `call_id` alone is only
      unique within its Session.
    * `agent` - the Session's name, for what goes on after the call
    * `session` - the Session as of the call's request, without `private`
    * `emit` - sends a piece of streamed output to the subscribers. It is not
      written to the Tape and may get lost.

  Keys and other secrets belong into the function of the tool, never into the
  arguments: those are written to the Tape.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Session

  typed_structor do
    field :session_id, String.t(), enforce: true
    field :call_id, Entry.call_id(), enforce: true
    field :agent, Shifu.agent(), enforce: true
    field :session, Session.t(), enforce: true
    field :emit, (term() -> :ok), enforce: true
  end

  @doc """
  A key that names this call across all Sessions.

  A service that gets it can recognize a request that is sent twice, and a job that
  goes on there can be found by it.
  """
  @spec idempotency_key(t()) :: String.t()
  def idempotency_key(%__MODULE__{session_id: session_id, call_id: call_id}),
    do: idempotency_key(session_id, call_id)

  @doc "The same key, for who only knows of the call from the Tape."
  @spec idempotency_key(String.t(), Entry.call_id()) :: String.t()
  def idempotency_key(session_id, call_id), do: "#{session_id}:#{call_id}"
end
