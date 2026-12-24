defmodule Shifu.Kernel.OpenCall do
  @moduledoc """
  What is going on with a call that has no outcome yet. Lives in memory only.

  ## Status

    * `:requested` - it is on the Tape, and has certainly not started
    * `:running` - a worker runs it
    * `:lost` - it may have been running before a restart, and has to be recovered
    * `:elsewhere` - it goes on outside of this node, somebody will report
    * `:recovering` - the tool is asked what became of it
    * `:unknown` - nobody can tell, the application has to decide
    * `:retrying` - it may run again as soon as the plugins let it
    * `:blocked` - it has a result, but a plugin broke on it
    * `:cancelling` - a stop covers it, and it is being ended

  ## Fields

    * `ref` - what the tool returned last, also if it is not on the Tape
    * `request` - the Session right after the request, `nil` if it has to be
      computed again
    * `asked?` - whether the tool was asked to recover it, which happens once
    * `safe?` - whether the tool said that it may run again
    * `result` - with `:blocked`, what to write
    * `reason` - with `:retrying` why it has to wait, with `:unknown` what happened
    * `worker` - runs the call, or keeps its result
    * `reported?` - whether the worker has a result
    * `unsure?` - whether nobody could tell what it did, at some point
    * `timer` - until the worker has taken too long
    * `helper` - asks the tool to recover or cancel, with its time limit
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
    :timer,
    :helper,
    asked?: false,
    safe?: false,
    reported?: false,
    unsure?: false
  ]

  @type process :: {pid(), reference()}

  @type t :: %__MODULE__{
          id: Entry.call_id(),
          status:
            :requested
            | :running
            | :lost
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
          timer: reference() | nil,
          asked?: boolean(),
          safe?: boolean(),
          reported?: boolean(),
          unsure?: boolean()
        }
end
