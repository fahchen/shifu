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
    * `result` - with `:finished`, the entry to write, and what comes along with it
    * `crash` - with `:finished`, how a plugin broke on the result
    * `worker` - runs the call, or keeps its result until that is written
    * `timer` - until the worker has taken too long
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.PluginCrash
  alias Shifu.Session

  typed_structor do
    field :id, Entry.call_id(), enforce: true
    field :status, :requested | :running | :finished, enforce: true
    field :request, Session.t()
    field :result, result()
    field :crash, PluginCrash.t()
    field :worker, {pid(), reference()}
    field :timer, reference()
  end

  @type result :: {Entry.t(), added :: [Entry.t()]}
end
