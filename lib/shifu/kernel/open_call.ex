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
    * `result` - with `:finished`, the entry to write, and what comes along with it,
      or the rewind the tool asked for
    * `crash` - with `:finished`, how a plugin broke on the result
    * `worker` - runs the call, or keeps its result until that is written
    * `timer` - until the worker has taken too long, or, for a fork that was asked
      to end, until it is ended without its answer
    * `kills` - how often its fork was killed as it started
    * `line` - the name of the fork that the call opened. The worker is the
      supervisor of its processes.
    * `branches` - what that supervisor was started under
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
    field :kills, non_neg_integer(), default: 0
    field :line, String.t()
    field :branches, pid()
  end

  @type result :: {Entry.t(), added :: [Entry.t()] | Shifu.Kernel.ModelRewind.wanted()}
end
