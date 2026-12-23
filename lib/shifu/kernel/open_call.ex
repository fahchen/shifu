defmodule Shifu.Kernel.OpenCall do
  @moduledoc """
  What is going on with a call that has no outcome yet. Lives in memory only.

  ## Status

    * `:requested` - it is on the Tape, and has certainly not started
    * `:running` - a worker runs it
    * `:elsewhere` - it goes on outside of this node, somebody will report
    * `:recovering` - the executor is asked what became of it
    * `:unknown` - nobody can tell, the application has to decide
    * `:retrying` - it may run again as soon as the plugins let it
    * `:blocked` - it has a result, but a plugin broke on it
    * `:cancelling` - a stop covers it, and it is being ended

  ## Fields

    * `ref` - what the executor returned last, also if it is not on the Tape
    * `request` - the Session right after the request, `nil` if it has to be
      computed again
    * `crashes` - how often a worker died without a result
    * `result` - with `:blocked`, what to write
    * `reason` - with `:retrying`, why it has to wait
    * `worker` - runs the call, or keeps its result
    * `reported?` - whether the worker has a result
    * `helper` - asks the executor to recover or cancel, with its time limit
  """

  alias Shifu.Entry
  alias Shifu.Session

  @enforce_keys [:id, :status]
  defstruct [
    :id,
    :status,
    :ref,
    :request,
    :result,
    :reason,
    :worker,
    :helper,
    crashes: 0,
    reported?: false
  ]

  @type process :: {pid(), reference()}

  @type t :: %__MODULE__{
          id: Entry.call_id(),
          status:
            :requested
            | :running
            | :elsewhere
            | :recovering
            | :unknown
            | :retrying
            | :blocked
            | :cancelling,
          ref: term(),
          request: Session.t() | nil,
          result: Entry.t() | nil,
          reason: term(),
          worker: process() | nil,
          helper: {pid(), reference(), timer :: reference()} | nil,
          crashes: non_neg_integer(),
          reported?: boolean()
        }
end
