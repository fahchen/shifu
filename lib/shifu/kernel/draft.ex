defmodule Shifu.Kernel.Draft do
  @moduledoc """
  A group of entries that is not written yet, and the state it would lead to.

    * `state` - the state after the group
    * `entries` - the group, with the positions it will get. Newest first, use
      `entries/1`.
    * `requests` - for each call the group leaves open, the Session right after
      it was requested
    * `notices` - what to tell the application, newest first
    * `written_at` - the time all of it is written
    * `fresh?` - the line was idle before, which is for a Run that the group opens
    * `ask` - how a plugin is asked: which process runs its callback is not up to the
      draft

  Nothing here has happened yet. If the group can't be written, the draft is
  dropped and the state before it still holds. If a plugin crashes on it, the caller
  gets the crash and goes on from the draft it had before.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.State
  alias Shifu.Plugin
  alias Shifu.PluginCrash
  alias Shifu.Session

  typed_structor do
    field :state, State.t(), enforce: true
    field :written_at, DateTime.t(), enforce: true
    field :ask, ask(), enforce: true
    field :fresh?, boolean(), default: true
    field :entries, [Entry.t()], default: []
    field :requests, %{optional(Entry.call_id()) => Session.t()}, default: %{}
    field :notices, [notice()], default: []
  end

  @typedoc "Calls a callback of a plugin, see `Shifu.Kernel.Callback.call/4`."
  @type ask ::
          (PluginConfig.t(), callback :: atom(), args :: [term()], Callback.check() ->
             {:ok, term()} | {:crash, PluginCrash.t()})

  @type notice :: {:invalid_proposal, Plugin.id(), reason :: term(), entry :: term()}

  @doc "An empty group on top of `state`, whose plugins are asked with `ask`."
  @spec new(State.t(), DateTime.t(), ask()) :: t()
  def new(%State{} = state, %DateTime{} = written_at, ask),
    do: %__MODULE__{state: state, written_at: written_at, ask: ask}

  @doc "The group in the order of the Tape."
  @spec entries(t()) :: [Entry.t()]
  def entries(%__MODULE__{entries: entries}), do: Enum.reverse(entries)

  @doc "The position the next entry gets."
  @spec next_position(t()) :: Entry.position()
  def next_position(%__MODULE__{state: %{session: %{line: line, number: number}}}),
    do: {line, number + 1}

  @doc "Adds an entry to the group, unless a plugin crashes on it, see `apply_entry/2`."
  @spec put(t(), Entry.t()) :: {:ok, t()} | {:crash, PluginCrash.t()}
  def put(%__MODULE__{} = draft, %Entry{} = entry),
    do: apply_entry(draft, Entry.put_position(entry, next_position(draft), draft.written_at))

  @doc """
  Applies entries that are on the Tape already, one after the other.
  """
  @spec catch_up(t(), [State.step()]) :: {:ok, t()} | {:crash, PluginCrash.t()}
  def catch_up(%__MODULE__{} = draft, entries) do
    Enum.reduce_while(entries, {:ok, draft}, fn entry, {:ok, draft} ->
      case apply_entry(draft, entry) do
        {:ok, draft} -> {:cont, {:ok, draft}}
        crash -> {:halt, crash}
      end
    end)
  end

  @doc """
  Applies an entry that has its position. One that is not on the path of the line
  changes nothing of the Session, but for the number and the IDs if the line has left
  it, and only plugins that see the whole Tape are shown it.
  """
  @spec apply_entry(t(), State.step()) :: {:ok, t()} | {:crash, PluginCrash.t()}
  def apply_entry(%__MODULE__{} = draft, {:off, entry}) do
    draft = draft |> add(entry) |> update_session(&Session.skip(&1, entry))
    whole = draft.state.config.whole_tape

    plugins =
      draft.state
      |> State.plugins(:apply_entry)
      |> Enum.filter(&(PluginConfig.id(&1) in whole))

    apply_plugins(draft, entry, plugins)
  end

  def apply_entry(%__MODULE__{} = draft, %Entry{} = entry) do
    draft = add(draft, entry)
    draft = %{draft | state: State.note_on_path(draft.state, entry)}
    draft = put_in(draft.state.session, State.record_in_session(draft.state, entry))

    with {:ok, draft} <- apply_plugins(draft, entry, State.plugins(draft.state, :apply_entry)),
         do: {:ok, finish(draft, entry)}
  end

  defp add(%{state: state} = draft, entry),
    do: %{draft | state: %{state | lines: Lines.add(state.lines, entry)}}

  defp apply_plugins(draft, _entry, []), do: {:ok, draft}

  defp apply_plugins(draft, entry, [plugin | plugins]) do
    with {:ok, state} <- State.apply_entry(draft.state, plugin, entry, draft.ask),
         do: apply_plugins(%{draft | state: state}, entry, plugins)
  end

  defp finish(draft, entry) do
    draft = update_session(draft, &Session.prune(&1, entry))
    %{draft | entries: [entry | draft.entries], requests: requests(draft, entry)}
  end

  defp requests(draft, %Entry{type: :call_requested} = entry),
    do: Map.put(draft.requests, Entry.position(entry), draft.state.session)

  defp requests(draft, %Entry{type: :call_finished, data: data}),
    do: Map.delete(draft.requests, data.call_id)

  # With these, calls may end that have no other entry for that.
  defp requests(%{state: %{session: %{calls: calls}}} = draft, %Entry{type: type})
       when type in [:run_restarted, :run_finished],
       do:
         Map.filter(draft.requests, fn {id, _session} ->
           match?(%{^id => %{outcome: nil}}, calls)
         end)

  defp requests(draft, _entry), do: draft.requests

  defp update_session(%{state: state} = draft, fun),
    do: %{draft | state: %{state | session: fun.(state.session)}}

  @doc "Opens a Run, unless a plugin crashes on it."
  @spec open_run(t(), Entry.kind()) :: {:ok, t()} | {:crash, PluginCrash.t()}
  def open_run(%__MODULE__{} = draft, kind),
    do: put(draft, Entry.run_started(kind, draft.fresh?))

  @doc "Tells the application something, whether the group is written or not."
  @spec notify(t(), notice()) :: t()
  def notify(%__MODULE__{} = draft, notice), do: %{draft | notices: [notice | draft.notices]}
end
