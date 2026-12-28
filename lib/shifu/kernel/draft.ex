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

  Nothing here has happened yet. If the group can't be written, the draft is
  dropped and the state before it still holds.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.State
  alias Shifu.Plugin
  alias Shifu.PluginCrash
  alias Shifu.Session

  typed_structor do
    field :state, State.t(), enforce: true
    field :written_at, DateTime.t(), enforce: true
    field :entries, [Entry.t()], default: []
    field :requests, %{optional(Entry.call_id()) => Session.t()}, default: %{}
    field :notices, [notice()], default: []
  end

  @type notice ::
          {:plugin_crashed, PluginCrash.t()}
          | {:invalid_proposal, Plugin.id(), reason :: term(), entry :: term()}

  @doc "An empty group on top of `state`."
  @spec new(State.t(), DateTime.t()) :: t()
  def new(%State{} = state, %DateTime{} = written_at),
    do: %__MODULE__{state: state, written_at: written_at}

  @doc "The group in the order of the Tape."
  @spec entries(t()) :: [Entry.t()]
  def entries(%__MODULE__{entries: entries}), do: Enum.reverse(entries)

  @doc "The position the next entry gets."
  @spec next_position(t()) :: Entry.position()
  def next_position(%__MODULE__{state: state}), do: state.session.position + 1

  @doc "The number the next entry of the line gets."
  @spec next_number(t()) :: Entry.line_number()
  def next_number(%__MODULE__{state: state}),
    do: Lines.next_number(state.lines, state.session.branch)

  @doc "Adds an entry to the group, unless a plugin crashes on it, see `apply_entry/2`."
  @spec put(t(), Entry.t()) :: {:ok, t()} | {:crash, PluginCrash.t(), t()}
  def put(%__MODULE__{} = draft, %Entry{} = entry) do
    entry = %{entry | branch: draft.state.session.branch}
    apply_entry(draft, Entry.put_position(entry, next_position(draft), draft.written_at))
  end

  @doc """
  Applies entries that are on the Tape already, one after the other.
  """
  @spec catch_up(t(), [State.step()]) :: {:ok, t()} | {:crash, PluginCrash.t(), t()}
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
  changes nothing of the Session but its position and its IDs, and only plugins that
  see the whole Tape are shown it.

  If a plugin crashes that may be skipped, that is what happens from here on.
  """
  @spec apply_entry(t(), State.step()) :: {:ok, t()} | {:crash, PluginCrash.t(), t()}
  def apply_entry(%__MODULE__{} = draft, {:off, entry}) do
    {entry, draft} = number(draft, entry)
    draft = update_session(draft, &Session.skip(&1, entry))
    whole = draft.state.config.whole_tape

    plugins =
      draft.state
      |> State.plugins(:apply_entry)
      |> Enum.filter(&(PluginConfig.id(&1) in whole))

    apply_plugins(draft, entry, plugins)
  end

  def apply_entry(%__MODULE__{} = draft, %Entry{} = entry) do
    {entry, draft} = number(draft, entry)
    draft = %{draft | state: State.note(draft.state, entry)}
    draft = update_session(draft, &Session.record(&1, entry))

    with {:ok, draft} <- apply_plugins(draft, entry, State.plugins(draft.state, :apply_entry)),
         do: {:ok, finish(draft, entry)}
  end

  defp number(%{state: state} = draft, entry) do
    {entry, lines} = Lines.add(state.lines, entry)
    {entry, %{draft | state: %{state | lines: lines}}}
  end

  @doc """
  Drops the group and goes back to `state`.

  The plugins it skips stay skipped, and the notices stay.
  """
  @spec drop(t(), State.t()) :: t()
  def drop(%__MODULE__{} = draft, %State{} = state) do
    %{draft | state: %{state | skipped: draft.state.skipped}, entries: [], requests: %{}}
  end

  @doc """
  Takes note of a crash. A plugin that may be skipped isn't asked again.
  """
  @spec crashed(t(), PluginCrash.t()) :: t()
  def crashed(%__MODULE__{} = draft, %PluginCrash{} = crash) do
    draft = notify(draft, {:plugin_crashed, crash})
    if skippable?(draft, crash), do: skip(draft, crash), else: draft
  end

  @doc "Whether the Session can go on without the plugin that crashed."
  @spec skippable?(t(), PluginCrash.t()) :: boolean()
  def skippable?(%__MODULE__{state: state}, %PluginCrash{plugin: id}),
    do: Enum.any?(state.config.plugins, &(PluginConfig.id(&1) == id and &1.on_crash == :skip))

  defp apply_plugins(draft, _entry, []), do: {:ok, draft}

  defp apply_plugins(draft, entry, [plugin | plugins]) do
    case State.apply_entry(draft.state, plugin, entry) do
      {:ok, state} ->
        apply_plugins(%{draft | state: state}, entry, plugins)

      {:crash, crash} ->
        draft = crashed(draft, crash)

        if skippable?(draft, crash),
          do: apply_plugins(draft, entry, plugins),
          else: {:crash, crash, draft}
    end
  end

  defp finish(draft, entry) do
    draft = update_session(draft, &Session.prune(&1, entry))
    %{draft | entries: [entry | draft.entries], requests: requests(draft, entry)}
  end

  defp requests(draft, %Entry{type: :call_requested, number: id}),
    do: Map.put(draft.requests, id, draft.state.session)

  defp requests(draft, %Entry{type: :call_finished, data: data}),
    do: Map.delete(draft.requests, data.call_id)

  defp requests(draft, _entry), do: draft.requests

  defp update_session(%{state: state} = draft, fun),
    do: %{draft | state: %{state | session: fun.(state.session)}}

  defp skip(draft, crash), do: %{draft | state: State.skip(draft.state, crash)}

  @doc "Tells the application something, whether the group is written or not."
  @spec notify(t(), notice()) :: t()
  def notify(%__MODULE__{} = draft, notice), do: %{draft | notices: [notice | draft.notices]}
end
