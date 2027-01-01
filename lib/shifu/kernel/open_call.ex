defmodule Shifu.Kernel.OpenCall do
  @moduledoc """
  What is going on with a call that has no outcome yet. Lives in memory only.

  ## Status

    * `:requested` - it is on the Tape, and has certainly not started
    * `:running` - the process of its plugin has it, or a fork
    * `:interrupted` - the Run that waits for it broke, and it has ended with that
    * `:finished` - it has a result that is not on the Tape yet, for instance
      because something else is being written

  ## Fields

    * `request` - with `:requested`, the Session right after the request. After a restart
      it is there once the plugins have caught up. It stays if the call may run again.
    * `result` - with `:finished`, the entry to write, and what comes along with it,
      or the rewind the tool asked for
    * `stop?` - whoever runs it was told to end it

  Of a tool:

    * `plugin` - whose tool it is, and the process that has it, or had
    * `try` - the first one whose output still counts
    * `failures` - how often it had failed before its plugin got it

  Of a fork:

    * `line` - its name
    * `worker` - the supervisor of its processes, and the monitor of that
    * `forks` - what that supervisor was started under
    * `timer` - once it was asked to end, until it is ended without its answer
    * `kills` - how often it was killed as it started
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Session

  typed_structor do
    field :id, Entry.call_id(), enforce: true
    field :status, :requested | :running | :interrupted | :finished, enforce: true
    field :request, Session.t()
    field :result, result()
    field :stop?, boolean(), default: false
    field :plugin, {pid(), Shifu.Plugin.id()}
    field :try, pos_integer(), default: 1
    field :failures, non_neg_integer(), default: 0
    field :line, String.t()
    field :worker, {pid(), reference()}
    field :forks, pid()
    field :timer, reference()
    field :kills, non_neg_integer(), default: 0
  end

  @type result :: {Entry.t(), added :: [Entry.t()] | Shifu.Kernel.ModelRewind.wanted()}

  @doc "Whether it was ended before it had a result."
  @spec cancelled?(t()) :: boolean()
  def cancelled?(%__MODULE__{status: :interrupted}), do: true
  def cancelled?(%__MODULE__{result: {%Entry{data: %{outcome: :cancelled}}, _added}}), do: true
  def cancelled?(%__MODULE__{}), do: false
end
