defmodule Shifu.Executor.Context do
  @moduledoc """
  What an executor knows about the call it works on.

    * `session_id` and `call_id` - identify the call. `call_id` alone is only
      unique within its Session.
    * `agent` - where to report the result of a call that goes on elsewhere
    * `session` - the Session as of the call's request, without `private`. Only
      `c:Shifu.Executor.run/2` gets it, `nil` otherwise.
    * `opts` - the options the executor was registered with. They are never
      written to the Tape, so keys and other secrets belong here.
    * `emit` - sends a piece of streamed output to the subscribers. It is not
      written to the Tape and may get lost.
  """

  alias Shifu.Entry
  alias Shifu.Session

  @enforce_keys [:session_id, :call_id, :agent, :emit]
  defstruct [:session_id, :call_id, :agent, :session, :emit, opts: []]

  @type t :: %__MODULE__{
          session_id: String.t(),
          call_id: Entry.call_id(),
          agent: Shifu.agent(),
          session: Session.t() | nil,
          opts: keyword(),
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
