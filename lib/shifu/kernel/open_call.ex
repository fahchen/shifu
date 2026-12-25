defmodule Shifu.Kernel.OpenCall do
  @moduledoc """
  What is going on with a call that has no outcome yet. Lives in memory only.

  ## Status

    * `:requested` - it is on the Tape, and has certainly not started
    * `:running` - a worker runs it
    * `:finished` - it has a result that is not on the Tape yet, for instance
      because a plugin broke on it

  ## Fields

    * `request` - with `:requested`, the Session right after the request
    * `result` - with `:finished`, what to write
    * `worker` - runs the call, or keeps its result until that is written
    * `timer` - until the worker has taken too long
  """

  alias Shifu.Entry
  alias Shifu.Session

  @enforce_keys [:id, :status]
  defstruct [:id, :status, :request, :result, :worker, :timer]

  @type t :: %__MODULE__{
          id: Entry.call_id(),
          status: :requested | :running | :finished,
          request: Session.t() | nil,
          result: Entry.t() | nil,
          worker: {pid(), reference()} | nil,
          timer: reference() | nil
        }
end
