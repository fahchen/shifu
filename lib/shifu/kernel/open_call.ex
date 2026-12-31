defmodule Shifu.Kernel.OpenCall do
  @moduledoc """
  What is going on with a call that has no outcome yet. Lives in memory only.

  ## Status

    * `:requested` - it is on the Tape, and has certainly not started
    * `:running` - the process of its plugin has it, or a fork
    * `:finished` - it has a result that is not on the Tape yet, for instance
      because a plugin broke on it

  ## Fields

    * `request` - with `:requested`, the Session right after the request. After a restart
      it is there once the plugins have caught up.
    * `result` - with `:finished`, the entry to write, and what comes along with it,
      or the rewind the tool asked for
    * `crash` - with `:finished`, how a plugin broke on the result
    * `stop?` - whoever runs it was told to end it

  Of a tool:

    * `plugin` - whose tool it is, and the process that has it, or had

  Of a fork:

    * `line` - its name
    * `worker` - the supervisor of its processes, and the monitor of that
    * `branches` - what that supervisor was started under
    * `timer` - once it was asked to end, until it is ended without its answer
    * `kills` - how often it was killed as it started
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
    field :stop?, boolean(), default: false
    field :plugin, {pid(), Shifu.Plugin.id()}
    field :line, String.t()
    field :worker, {pid(), reference()}
    field :branches, pid()
    field :timer, reference()
    field :kills, non_neg_integer(), default: 0
  end

  @type result :: {Entry.t(), added :: [Entry.t()] | Shifu.Kernel.ModelRewind.wanted()}

  @doc "Whether it was ended before it had a result."
  @spec cancelled?(t()) :: boolean()
  def cancelled?(%__MODULE__{result: {%Entry{data: %{outcome: :cancelled}}, _added}}), do: true
  def cancelled?(%__MODULE__{}), do: false
end
