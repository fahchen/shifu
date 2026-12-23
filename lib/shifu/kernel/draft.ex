defmodule Shifu.Kernel.Draft do
  @moduledoc """
  A group of entries that is not written yet, and the state it would lead to.

    * `state` - the state after the group
    * `entries` - the group, with the positions it will get. Newest first, use
      `entries/1`.
    * `requests` - for each call the group leaves open, the Session right after
      it was requested
    * `notices` - what to tell the application, newest first
    * `at` - the time all of it is written

  Nothing here has happened yet. If the group can't be written, the draft is
  dropped and the state before it still holds.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.State
  alias Shifu.PluginCrash
  alias Shifu.Session

  @enforce_keys [:state, :at]
  defstruct [:state, :at, entries: [], requests: %{}, notices: []]

  @type notice :: {:plugin_crashed, PluginCrash.t()}

  @type t :: %__MODULE__{
          state: State.t(),
          at: DateTime.t(),
          entries: [Entry.t()],
          requests: %{optional(Entry.call_id()) => Session.t()},
          notices: [notice()]
        }

  @doc "An empty group on top of `state`."
  @spec new(State.t(), DateTime.t()) :: t()
  def new(%State{} = state, %DateTime{} = at), do: %__MODULE__{state: state, at: at}

  @doc "The group in the order of the Tape."
  @spec entries(t()) :: [Entry.t()]
  def entries(%__MODULE__{entries: entries}), do: Enum.reverse(entries)

  @doc "The position the next entry gets."
  @spec next_position(t()) :: Entry.position()
  def next_position(%__MODULE__{state: state}), do: state.session.position + 1

  @doc """
  Adds an entry, unless a plugin crashes on it.

  A plugin that may be skipped is skipped from here on instead.
  """
  @spec put(t(), Entry.t()) :: {:ok, t()} | {:crash, PluginCrash.t(), t()}
  def put(%__MODULE__{} = draft, %Entry{} = entry) do
    entry = Entry.put_position(entry, next_position(draft), draft.at)

    draft
    |> record(entry)
    |> apply_plugins(entry, State.plugins(draft.state))
  end

  @doc """
  Adds an entry that has to be written whatever the plugins make of it.

  That is a stop, and what the kernel writes because of it. A plugin that
  crashes is broken from here on: its state no longer matches the Tape.
  """
  @spec force(t(), Entry.t()) :: t()
  def force(%__MODULE__{} = draft, %Entry{} = entry) do
    replay(draft, Entry.put_position(entry, next_position(draft), draft.at))
  end

  @doc "Adds an entry that is on the Tape already."
  @spec replay(t(), Entry.t()) :: t()
  def replay(%__MODULE__{} = draft, %Entry{} = entry) do
    working = Enum.reject(draft.state.config.plugins, &State.broken?(draft.state, &1))

    working
    |> Enum.reduce(record(draft, entry), fn plugin, draft ->
      case State.update_session(draft.state, plugin, :apply_entry, entry) do
        {:ok, state} -> %{draft | state: state}
        {:crash, crash} -> break(draft, crash)
      end
    end)
    |> finish(entry)
  end

  @doc """
  Drops the group and goes back to `state`.

  What was found out about broken plugins stays, and so do the notices.
  """
  @spec drop(t(), State.t()) :: t()
  def drop(%__MODULE__{} = draft, %State{} = state) do
    broken = Map.merge(state.broken, draft.state.broken)
    %{draft | state: %{state | broken: broken}, entries: [], requests: %{}}
  end

  @doc """
  Takes note of a crash, and breaks the plugin if it may be skipped.

  Any other plugin gets another chance: nothing is written, so its state still
  matches the Tape.
  """
  @spec crashed(t(), PluginCrash.t()) :: t()
  def crashed(%__MODULE__{} = draft, %PluginCrash{} = crash),
    do: if(skippable?(draft, crash), do: break(draft, crash), else: notify(draft, crash))

  @doc "Whether the Session can go on without the plugin that crashed."
  @spec skippable?(t(), PluginCrash.t()) :: boolean()
  def skippable?(%__MODULE__{state: state}, %PluginCrash{plugin: module}),
    do: Enum.any?(state.config.plugins, &(&1.module == module and &1.on_crash == :skip))

  defp apply_plugins(draft, entry, []), do: {:ok, finish(draft, entry)}

  defp apply_plugins(draft, entry, [plugin | plugins]) do
    case State.update_session(draft.state, plugin, :apply_entry, entry) do
      {:ok, state} ->
        apply_plugins(%{draft | state: state}, entry, plugins)

      {:crash, crash} ->
        draft = crashed(draft, crash)

        if skippable?(draft, crash),
          do: apply_plugins(draft, entry, plugins),
          else: {:crash, crash, draft}
    end
  end

  defp record(draft, entry),
    do: update_session(draft, &Session.record(&1, entry))

  defp finish(draft, entry) do
    draft = update_session(draft, &Session.prune(&1, entry))
    %{draft | entries: [entry | draft.entries], requests: requests(draft, entry)}
  end

  defp requests(draft, %Entry{type: :call_requested, position: position}),
    do: Map.put(draft.requests, position, draft.state.session)

  defp requests(draft, %Entry{type: :call_finished, data: data}),
    do: Map.delete(draft.requests, data.call_id)

  defp requests(draft, _entry), do: draft.requests

  defp update_session(%{state: state} = draft, fun),
    do: %{draft | state: %{state | session: fun.(state.session)}}

  defp break(draft, crash),
    do: notify(%{draft | state: State.break(draft.state, crash)}, crash)

  defp notify(draft, crash), do: %{draft | notices: [{:plugin_crashed, crash} | draft.notices]}
end
