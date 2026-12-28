defmodule Shifu.Session do
  @moduledoc """
  The current state of a Session, computed from its Tape.

  The same entries, code and plugin configuration give the same Session. It
  holds plain data only: a process, reference or function would mean nothing
  after a restart.

  ## Fields

    * `id`
    * `branch` - the line this is the Session of, `nil` for the main one. It is
      computed from the entries on the path of that line.
    * `position` - of the last entry of the Tape that was looked at, 0 for an empty
      one. Those of other lines and of parts that a rewind has left count here too.
    * `run` - the open `Shifu.Session.Run`, or `nil`
    * `calls` - by call ID, which is a number in the line, every `Shifu.Session.Call` that is not finished and
      the finished ones of the open Run
    * `ids` - which IDs sent by the application are on the Tape, and at what position.
      All lines share them, and a rewind doesn't give them back.
    * `tools` - what a model may ask for, by name: the `description`,
      `input_schema` and `output_schema` of every tool that isn't internal. Not on
      the Tape, it comes from the plugins.
      The loop that asks the model has to deny it everything else, because only
      the loop knows which calls are the model's.
    * `assigns` - state that is shared by the application, the plugins and the tools
    * `private` - state of each plugin, by `t:Shifu.Plugin.id/0`. A plugin only sees its
      own.
    * `configured` - the data of the last `:configured` entry, without its metadata.
      `nil` if there is none, and in what plugins and tools get to see, which holds the
      options of no other plugin.
    * `plugin` - the plugin that is looking at the Session, as the Tape names it, see
      `t:Shifu.Plugin.id/0`. `nil` outside of the callbacks of a plugin.

  The kernel owns every field except `assigns` and `private`.

  ## Applying an entry

  Plugins see each entry between two steps of the kernel, so that a finished
  call can still be looked up while they handle its result:

    1. `record/2` updates the fields the kernel owns, and puts the values of an
       `:assigned` entry into `assigns`
    2. each plugin updates `assigns` and its own `private`, between `view/2`
       and `merge/3`
    3. `prune/2` drops the calls nobody needs any more
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Plugin
  alias Shifu.Session.Call
  alias Shifu.Session.Run

  typed_structor do
    field :id, String.t(), enforce: true
    field :run, Run.t()
    field :branch, Entry.branch()
    field :position, non_neg_integer(), default: 0
    field :calls, %{optional(Entry.call_id()) => Call.t()}, default: %{}
    field :ids, %{optional({Entry.type(), term()}) => Entry.position()}, default: %{}
    field :tools, %{optional(String.t()) => tool()}, default: %{}
    field :assigns, map(), default: %{}
    field :private, map(), default: %{}
    field :plugin, Plugin.id()
    field :configured, Shifu.Kernel.PluginList.t()
  end

  @type tool :: %{description: String.t() | nil, input_schema: map(), output_schema: map()}

  @doc "The Session of an empty Tape."
  @spec new(String.t()) :: t()
  def new(id) when is_binary(id), do: %__MODULE__{id: id}

  @doc """
  Updates the Session with the next entry, as far as that is up to the kernel.

  The entry must have the position right after the Session's. It is not checked
  against the rules for writing: that happens before an entry gets this far. An
  entry that the kernel hasn't numbered has the number of its position.
  """
  @spec record(t(), Entry.t()) :: t()
  def record(%__MODULE__{} = session, %Entry{} = entry) do
    session = skip(session, entry)
    update(session, entry.number || entry.position, entry.type, entry.data)
  end

  @doc """
  Passes over the next entry, which is not on the path of the line. Its ID counts all
  the same.
  """
  @spec skip(t(), Entry.t()) :: t()
  def skip(%__MODULE__{position: last} = session, %Entry{position: position} = entry) do
    if position != last + 1 do
      raise ArgumentError,
            "expected the entry at position #{last + 1}, got: #{inspect(position)}"
    end

    remember_id(%{session | position: position}, entry)
  end

  @doc """
  Drops finished calls once every plugin has seen the entry.

  Those of the open Run stay until it is finished.
  """
  @spec prune(t(), Entry.t()) :: t()
  def prune(%__MODULE__{run: run} = session, %Entry{type: type})
      when is_nil(run) or type == :run_finished do
    unfinished = Map.filter(session.calls, fn {_id, call} -> call.outcome == nil end)
    %{session | calls: unfinished}
  end

  def prune(%__MODULE__{} = session, %Entry{}), do: session

  @doc """
  The Session as `plugin` gets to see it.

  `private` holds only what that plugin stored, so it can't read or change what
  belongs to another one. `plugin` says who it is.
  """
  @spec view(t(), Plugin.id()) :: t()
  def view(%__MODULE__{} = session, plugin),
    do: %{
      session
      | private: Map.get(session.private, plugin, %{}),
        plugin: plugin,
        configured: nil
    }

  @doc """
  Takes over what `plugin` changed in its view.

  That is `assigns` and its own `private`. A change to any other field is
  ignored, because only the kernel may change those.
  """
  @spec merge(t(), Plugin.id(), t()) :: t()
  def merge(%__MODULE__{} = session, plugin, %__MODULE__{assigns: assigns, private: private}),
    do: %{session | assigns: assigns, private: Map.put(session.private, plugin, private)}

  @doc "The fields of a view that a plugin changed though `merge/3` ignores them."
  @spec ignored(t(), t()) :: [atom()]
  def ignored(%__MODULE__{} = view, %__MODULE__{} = returned) do
    for {field, value} <- Map.from_struct(view),
        field not in [:assigns, :private],
        Map.fetch!(returned, field) !== value,
        do: field
  end

  @doc """
  The position at which the application already sent this entry, if it did.

  An input, a stop, a call and what comes from `Shifu.append/3` may use the same ID
  without clashing.
  """
  @spec find_duplicate(t(), Entry.t()) :: Entry.position() | nil
  def find_duplicate(%__MODULE__{ids: ids}, %Entry{} = entry), do: Map.get(ids, id_key(entry))

  @doc false
  # Under which key of `ids` an entry goes, `nil` if the application gave it no ID.
  @spec id_key(Entry.t()) :: {Entry.type(), term()} | nil
  def id_key(%Entry{data: %{input_id: id}}) when id != nil, do: {:input_received, id}
  def id_key(%Entry{data: %{stop_id: id}}) when id != nil, do: {:stop_requested, id}
  def id_key(%Entry{data: %{entry_id: id}}) when id != nil, do: {:custom, id}
  def id_key(%Entry{data: %{branch_id: id}}) when id != nil, do: {:branched, id}
  def id_key(%Entry{data: %{source: {:app, id}}}), do: {:call_requested, id}
  def id_key(%Entry{}), do: nil

  defp remember_id(session, entry) do
    case id_key(entry) do
      nil -> session
      key -> %{session | ids: Map.put_new(session.ids, key, entry.position)}
    end
  end

  # The first input after a stop starts again.
  defp update(%{run: %Run{} = run} = session, number, :input_received, _data)
       when is_integer(run.stopped_at) and run.stopped_at > run.started_at,
       do: %{session | run: %{run | started_at: number}}

  defp update(session, number, :input_received, _data), do: open_run(session, number)

  defp update(session, number, :call_requested, data) do
    call = %Call{
      tool: data.tool,
      args: data.args,
      source: data.source,
      meta: data.meta,
      fork: data[:fork] == true
    }

    session = open_run(session, number)
    %{session | calls: Map.put(session.calls, number, call)}
  end

  defp update(session, _number, :call_deferred, data) do
    update_call(session, data.call_id, fn call ->
      %{call | mode: :background, meta: Map.merge(call.meta, data.meta)}
    end)
  end

  defp update(session, _number, :call_finished, data),
    do: update_call(session, data.call_id, &%{&1 | outcome: data.outcome})

  # That of a rewind, which leaves nothing running: it covers the calls in the
  # background, too.
  defp update(session, number, :stop_requested, %{all: true}) do
    calls = Map.new(session.calls, fn {id, call} -> {id, stop_open(call)} end)
    run = session.run && %{session.run | stopped_at: number}
    %{session | run: run, calls: calls}
  end

  defp update(%{run: nil} = session, _number, :stop_requested, %{target: :run}), do: session

  defp update(session, number, :stop_requested, %{target: :run} = data) do
    calls = Map.new(session.calls, fn {id, call} -> {id, stop_foreground(call)} end)
    failed = data[:failed] || session.run.failed
    %{session | run: %{session.run | stopped_at: number, failed: failed}, calls: calls}
  end

  defp update(session, _number, :stop_requested, %{target: call_id}),
    do: update_call(session, call_id, &%{&1 | stopping: true})

  defp update(%{run: %Run{} = run} = session, _number, :run_finished, _data)
       when is_integer(run.stopped_at) and run.started_at > run.stopped_at,
       do: %{session | run: %Run{started_at: run.started_at}}

  defp update(session, _number, :run_finished, _data), do: %{session | run: nil}
  defp update(session, _number, type, _data) when type in [:custom, :branched], do: session

  defp update(session, _number, :configured, data),
    do: %{session | configured: Map.delete(data, :meta)}

  defp update(session, _number, :assigned, data),
    do: %{session | assigns: Map.merge(session.assigns, data.assigns)}

  defp open_run(%{run: nil} = session, number),
    do: %{session | run: %Run{started_at: number}}

  defp open_run(session, _number), do: session

  defp stop_foreground(%Call{mode: :foreground} = call), do: stop_open(call)
  defp stop_foreground(call), do: call

  defp stop_open(%Call{outcome: nil} = call), do: %{call | stopping: true}
  defp stop_open(call), do: call

  defp update_call(session, call_id, fun),
    do: %{session | calls: Map.update!(session.calls, call_id, fun)}
end
