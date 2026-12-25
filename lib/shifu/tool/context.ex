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

  alias Shifu.Entry
  alias Shifu.Session

  @enforce_keys [:session_id, :call_id, :agent, :session, :emit]
  defstruct [:session_id, :call_id, :agent, :session, :emit]

  @type t :: %__MODULE__{
          session_id: String.t(),
          call_id: Entry.call_id(),
          agent: Shifu.agent(),
          session: Session.t(),
          emit: (term() -> :ok)
        }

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
