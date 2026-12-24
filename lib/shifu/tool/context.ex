defmodule Shifu.Tool.Context do
  @moduledoc """
  What a tool knows about the call it works on.

    * `session_id` and `call_id` - identify the call. `call_id` alone is only
      unique within its Session.
    * `agent` - where to report the result of a call that goes on elsewhere
    * `session` - the Session as of the call's request, without `private`. Only
      `run` gets it, `nil` otherwise.
    * `emit` - sends a piece of streamed output to the subscribers. It is not
      written to the Tape and may get lost.

  Keys and other secrets belong into the function of the tool, never into the
  arguments: those are written to the Tape.
  """

  alias Shifu.Entry
  alias Shifu.Session

  @enforce_keys [:session_id, :call_id, :agent, :emit]
  defstruct [:session_id, :call_id, :agent, :session, :emit]

  @type t :: %__MODULE__{
          session_id: String.t(),
          call_id: Entry.call_id(),
          agent: Shifu.agent(),
          session: Session.t() | nil,
          emit: (term() -> :ok)
        }

  @doc """
  A key that names this call across all Sessions.

  It stays the same when the call is retried, so an external service can use it
  to recognize a repeated request.
  """
  @spec idempotency_key(t()) :: String.t()
  def idempotency_key(%__MODULE__{session_id: session_id, call_id: call_id}),
    do: "#{session_id}:#{call_id}"
end
