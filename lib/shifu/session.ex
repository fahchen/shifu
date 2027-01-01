defmodule Shifu.Session do
  @moduledoc """
  The current state of a Session, computed from its Tape.

  The same entries, code and plugin configuration give the same Session. It
  holds plain data only: a process, reference or function would mean nothing
  after a restart.

  ## Fields

    * `id`
    * `line` - the line this is the Session of, `"main"` or the name of a fork. It is
      computed from the entries on the path of that line.
    * `number` - of the last entry of that line, 0 if it has none. Those of a part that a
      rewind has left count here too.
    * `path` - the entries that led here, as stretches `{line, first, last}` of numbers,
      the newest first. `later?/3` goes by it.
    * `run` - the open `Shifu.Session.Run`, or `nil`
    * `calls` - by call ID, which is a position, every `Shifu.Session.Call` that is not
      finished and the finished ones of the open Run
    * `ids` - which IDs the application has sent to this line, and at what position they
      are. A rewind doesn't give them back.
    * `tools` - what a model may ask for, by name: the `description`,
      `input_schema` and `output_schema` of every tool that isn't internal. Not on
      the Tape, it comes from the plugins.
      The loop that asks the model has to deny it everything else, because only
      the loop knows which calls are the model's.
    * `assigns` - state that is shared by the application, the plugins and the tools
    * `private` - state of each plugin, by `t:Shifu.Plugin.id/0`. A plugin only sees its
      own.
    * `configured` - the data of the last `:plugins_changed` entry, without its metadata.
      `nil` if there is none, and in what plugins and tools get to see, which holds the
      options of no other plugin.
    * `plugin` - the plugin that is looking at the Session, as the Tape names it, see
      `t:Shifu.Plugin.id/0`. `nil` outside of the callbacks of a plugin.

  The kernel owns every field except `assigns` and `private`.

  ## Applying an entry

  Plugins see each entry between two steps of the kernel, so that a finished
  call can still be looked up while they handle its result:

    1. `record/2` updates the fields the kernel owns, and puts the values of an
       `:assigns_changed` entry into `assigns`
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
    field :line, Entry.line(), default: "main"
    field :number, non_neg_integer(), default: 0
    field :path, [{Entry.line(), Entry.line_number(), Entry.line_number()}], default: []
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
  Updates the Session with the next entry on its path, as far as that is up to the
  kernel.

  One of its own line must have the number right after the Session's. It is not checked
  against the rules for writing: that happens before an entry gets this far.

  If a Run was cut off, its calls end there, but for those that the entry says go on.
  """
  @spec record(t(), Entry.t()) :: t()
  def record(%__MODULE__{} = session, %Entry{} = entry) do
    session = session |> skip(entry) |> go_on(entry)
    update(session, Entry.position(entry), entry.type, entry.data)
  end

  defp lost(call, at),
    do: %{call | outcome: if(call.stopping, do: :cancelled, else: :unknown), lost_at: at}

  # Those that the Run waits for.
  defp each_open(session, fun) do
    calls =
      Map.new(session.calls, fn
        {id, %{mode: :foreground, outcome: nil} = call} -> {id, fun.(id, call)}
        other -> other
      end)

    %{session | calls: calls}
  end

  defp go_on(%{path: [{line, first, last} | earlier]} = session, %{line: line, number: number})
       when number == last + 1,
       do: %{session | path: [{line, first, number} | earlier]}

  defp go_on(session, %{line: line, number: number}),
    do: %{session | path: [{line, number, number} | session.path]}

  @doc """
  Passes over an entry that is not on the path of the line. The ID of one that the line
  has left counts all the same.
  """
  @spec skip(t(), Entry.t()) :: t()
  def skip(%__MODULE__{line: line, number: last} = session, %Entry{line: line} = entry) do
    if entry.number != last + 1 do
      raise ArgumentError,
            "expected the entry #{last + 1} of the line #{inspect(line)}, " <>
              "got: #{inspect(entry.number)}"
    end

    remember_id(%{session | number: entry.number}, entry)
  end

  def skip(%__MODULE__{} = session, %Entry{}), do: session

  @doc """
  Whether a position comes after another one on the path of the Session.

  Numbers alone only tell that within one line, and a path may go through several. What
  isn't on the path comes before all that is, and so does `{"main", 0}`.
  """
  @spec later?(t(), Entry.from(), Entry.from()) :: boolean()
  def later?(%__MODULE__{path: path}, one, other), do: place(path, one) > place(path, other)

  defp place(path, {line, number}) do
    off? = fn {of, first, last} -> of != line or number < first or number > last end

    case Enum.drop_while(path, off?) do
      [] -> {0, 0}
      stretches -> {length(stretches), number}
    end
  end

  @doc """
  Has the open Run end, with its foreground calls. That is what a stop of the Run does.
  """
  @spec stop_run(t()) :: t()
  def stop_run(%__MODULE__{run: nil} = session), do: session

  def stop_run(%__MODULE__{} = session) do
    session = each_open(session, fn _id, call -> %{call | stopping: true} end)
    %{session | run: %{session.run | stopping: true}}
  end

  @doc """
  Whether a request belongs to no Run: it comes from inside of a call that is in the
  background, see `Shifu.Tool.call/3`.
  """
  @spec background?(t(), Entry.t()) :: boolean()
  def background?(%__MODULE__{calls: calls}, %Entry{data: %{source: {:call, holder}}}),
    do: match?(%{^holder => %{mode: :background, outcome: nil}}, calls)

  def background?(%__MODULE__{}, %Entry{}), do: false

  @doc "The open calls that a call has made from inside, with those that they have."
  @spec inside(t(), Entry.call_id()) :: [Entry.call_id()]
  def inside(%__MODULE__{calls: calls} = session, holder) do
    Enum.flat_map(Enum.sort(calls), fn
      {id, %{source: {:call, ^holder}, outcome: nil}} -> [id | inside(session, id)]
      _other -> []
    end)
  end

  @doc "Whether a Run or a call is open."
  @spec open?(t()) :: boolean()
  def open?(%__MODULE__{run: run, calls: calls}),
    do: run != nil or Enum.any?(calls, fn {_id, call} -> call.outcome == nil end)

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
  def id_key(%Entry{data: %{entry_id: id}}) when id != nil, do: {:custom_recorded, id}
  def id_key(%Entry{data: %{rewind_id: id}}) when id != nil, do: {:thread_rewound, id}
  def id_key(%Entry{data: %{source: {:app, id}}}), do: {:call_requested, id}
  def id_key(%Entry{}), do: nil

  defp remember_id(session, entry) do
    case id_key(entry) do
      nil -> session
      key -> %{session | ids: Map.put_new(session.ids, key, Entry.position(entry))}
    end
  end

  defp update(session, at, :run_started, data),
    do: %{session | run: %Run{id: at, kind: data.kind}}

  # What was closed on purpose didn't fail.
  defp update(session, at, :run_restarted, %{kept: kept, again: again, reason: reason}) do
    count = if reason == :session_closed, do: 0, else: 1

    each_open(session, fn id, call ->
      cond do
        call.fork != false or id in kept -> call
        id in again -> %{call | interrupted: call.interrupted + count}
        true -> lost(call, at)
      end
    end)
  end

  defp update(session, at, :run_finished, _data),
    do: %{each_open(session, fn _id, call -> lost(call, at) end) | run: nil}

  defp update(session, at, :call_requested, data) do
    call = %Call{
      tool: data.tool,
      args: data.args,
      source: data.source,
      meta: data.meta,
      fork: Map.get(data, :fork, false)
    }

    %{session | calls: Map.put(session.calls, at, call)}
  end

  defp update(session, _at, :call_deferred, data) do
    update_call(session, data.call_id, fn call ->
      %{call | mode: :background, meta: Map.merge(call.meta, data.meta)}
    end)
  end

  defp update(session, _at, :call_awaited, data) do
    update_call(session, data.call_id, fn call ->
      %{call | mode: :foreground, meta: Map.merge(call.meta, data.meta)}
    end)
  end

  # Nobody waits any more for what it has asked for from inside.
  defp update(session, _at, :call_finished, data) do
    session
    |> update_call(data.call_id, &%{&1 | outcome: data.outcome})
    |> stop_calls(inside(session, data.call_id))
  end

  defp update(session, _at, :stop_requested, %{target: :run}), do: stop_run(session)

  defp update(session, _at, :stop_requested, %{target: call_id}),
    do: stop_calls(session, [call_id | inside(session, call_id)])

  defp update(session, _at, type, _data)
       when type in [
              :input_received,
              :custom_recorded,
              :fork_started,
              :thread_rewound,
              :fork_reported,
              :fork_closed,
              :session_closed
            ],
       do: session

  defp update(session, _at, :plugins_changed, data),
    do: %{session | configured: Map.delete(data, :meta)}

  defp update(session, _at, :assigns_changed, data),
    do: %{session | assigns: Map.merge(session.assigns, data.assigns)}

  defp stop_calls(session, ids),
    do: Enum.reduce(ids, session, &update_call(&2, &1, fn call -> %{call | stopping: true} end))

  defp update_call(session, call_id, fun),
    do: %{session | calls: Map.update!(session.calls, call_id, fun)}
end
