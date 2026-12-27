defmodule Shifu.Kernel.Round do
  @moduledoc """
  One round: from a message, or a look at what to do next, to a group of
  entries.

  It asks plugins, so it runs in a `Shifu.Kernel.EntryPipeline` and returns what is
  needed after that. A round ends with a `Shifu.Kernel.Draft`.
  The caller writes its entries to the Tape as one group and only then takes
  over its state. A draft without entries still carries notices, and says which
  plugins are skipped from here on.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Gate
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.State
  alias Shifu.Plugin
  alias Shifu.PluginCrash
  alias Shifu.Session

  @typedoc """
  Why nothing was written for a message.

    * `{:error, violation}` - the rules of the Tape don't allow it
    * `{:rejected, reason}` - a plugin denied it
    * `{:held, reason}` - a plugin has it wait, which is only for a call
    * `{:crash, crash}` - a plugin broke. The message can be sent again later.
  """
  @type refusal ::
          {:error, Rules.violation()}
          | {:rejected, term()}
          | {:held, term()}
          | {:crash, PluginCrash.t()}

  @typedoc "A call that a plugin proposed and another one holds."
  @type held :: %{plugin: Plugin.id(), entry: Entry.t(), reason: term()}

  @typedoc """
  Why there is nothing to write right now.

    * `held` - calls that wait for a plugin to let them pass
    * `wait` - what the plugin that was asked last waits for, `nil` if none does
    * `after` - when to ask again even if nothing happens, in milliseconds
  """
  @type idle :: %{held: [held()], wait: term(), after: pos_integer() | nil}

  @idle %{held: [], wait: nil, after: nil}

  @doc """
  Takes an entry that came from outside.

  That is an input, a call or another entry of the application, a move to the
  background, or the result of a call, with the values that the tool has `added` for
  `assigns`. Plugins are asked about it. A stop goes through
  `Shifu.Kernel.Runtime.force/3` instead.
  """
  @spec take(State.t(), Entry.t(), [Entry.t()], DateTime.t()) :: {:ok | refusal(), Draft.t()}
  def take(%State{} = state, %Entry{} = entry, added \\ [], at) do
    draft = Draft.new(state, at)

    with :ok <- Rules.check(state.session, entry),
         {:ok, draft} <- Gate.put(draft, from_app(entry), added) do
      {:ok, draft}
    else
      {:error, violation} -> {{:error, violation}, draft}
      {:deny, reason} -> {{:rejected, reason}, draft}
      {:hold, reason, _entry} -> {{:held, reason}, draft}
      {:crash, crash, crashed} -> {{:crash, crash}, Draft.drop(crashed, state)}
    end
  end

  @doc """
  Decides what to do next.

  Plugins are asked in order, and the first one with an answer decides. If its
  proposal is denied as a whole or isn't allowed, the next one is asked. None is
  while the Run is being stopped.
  """
  @spec next(State.t(), DateTime.t()) :: {:write, Draft.t()} | {:idle, idle(), Draft.t()}
  def next(%State{} = state, at) do
    plugins = if Plugin.stopping?(state.session), do: [], else: State.plugins(state, :propose)
    ask(Draft.new(state, at), plugins)
  end

  defp ask(draft, []), do: {:idle, @idle, draft}

  defp ask(draft, [plugin | later]) do
    view = Session.view(draft.state.session, PluginConfig.id(plugin))

    case PluginConfig.call(plugin, :propose, [view]) do
      {:ok, :pass} ->
        ask(draft, later)

      {:ok, {:wait, reason}} ->
        {:idle, %{@idle | wait: reason}, draft}

      {:ok, {:wait, reason, [after: ms]}} when is_integer(ms) ->
        {:idle, %{@idle | wait: reason, after: max(ms, 1)}, draft}

      {:ok, {:ok, []}} ->
        ask(draft, later)

      {:ok, {:ok, [_first | _rest] = entries}} ->
        propose(draft, plugin, later, entries)

      {:ok, other} ->
        {:crash, crash} = PluginConfig.wrong_answer(plugin, :propose, {:invalid_answer, other})
        give_up(Draft.crashed(draft, crash), draft.state, crash, later)

      {:crash, crash} ->
        give_up(Draft.crashed(draft, crash), draft.state, crash, later)
    end
  end

  defp propose(draft, plugin, later, entries) do
    result =
      Enum.reduce_while(entries, {draft, []}, fn entry, {draft, held} ->
        case add(draft, plugin, entry) do
          {:ok, draft} -> {:cont, {draft, held}}
          {:hold, held_call, draft} -> {:cont, {draft, [held_call | held]}}
          stop -> {:halt, stop}
        end
      end)

    case result do
      {%Draft{entries: [_first | _rest]} = written, _held} -> {:write, written}
      {%Draft{} = empty, held} -> {:idle, %{@idle | held: Enum.reverse(held)}, empty}
      {:deny, _reason} -> ask(draft, later)
      {:invalid, _reason, _entry} = mistake -> ask(invalid(draft, plugin, mistake), later)
      {:crash, crash, crashed} -> give_up(crashed, draft.state, crash, later)
    end
  end

  # It is all of the proposal or nothing. Nobody else has to wait for that plugin.
  defp invalid(draft, plugin, {:invalid, reason, entry}),
    do: Draft.notify(draft, {:invalid_proposal, PluginConfig.id(plugin), reason, entry})

  defp add(draft, plugin, entry) do
    with {:ok, entry} <- owned(entry, plugin),
         :ok <- Rules.check(draft.state.session, entry) do
      put(draft, plugin, entry)
    else
      {:error, reason} -> {:invalid, reason, entry}
    end
  end

  # A call nobody could be asked about is held. Everything else that goes wrong
  # takes the whole proposal with it.
  defp put(draft, plugin, entry) do
    id = PluginConfig.id(plugin)

    case Gate.put(draft, entry) do
      {:hold, reason, entry} ->
        {:hold, %{plugin: id, entry: entry, reason: reason}, draft}

      {:crash, %PluginCrash{callback: callback} = crash, crashed}
      when callback in [:prepare_entry, :revise_entry, :check_entry] and
             entry.type == :call_requested ->
        kept = %{draft | notices: crashed.notices}
        {:hold, %{plugin: id, entry: entry, reason: {:plugin_crashed, crash}}, kept}

      result ->
        result
    end
  end

  # Without a plugin that may be skipped the others can go on. Otherwise nothing
  # is written until something happens.
  defp give_up(crashed, state, crash, later) do
    draft = Draft.drop(crashed, state)

    if Draft.skippable?(draft, crash),
      do: ask(draft, later),
      else: {:idle, @idle, draft}
  end

  # What a plugin may propose, with the fields that say where it comes from.
  defp owned(entry, plugin) do
    if Rules.well_formed?(entry),
      do: owned(entry, entry.type, PluginConfig.id(plugin)),
      else: {:error, :malformed}
  end

  # A plugin has no way to open a branch.
  defp owned(%{data: %{fork: _fork}}, :call_requested, _plugin_id),
    do: {:error, :only_the_kernel}

  defp owned(%{data: %{source: nil} = data} = entry, :call_requested, plugin_id),
    do: {:ok, %{entry | data: %{data | source: plugin_id}}}

  # Or it would use up an ID of the application.
  defp owned(%{data: %{source: {:app, _id}}}, :call_requested, _plugin_id),
    do: {:error, :not_the_application}

  defp owned(%{data: data} = entry, type, plugin_id) when type in [:custom, :assigned],
    do: {:ok, %{entry | data: %{data | by: plugin_id, beside: nil, entry_id: nil}}}

  defp owned(%{data: data} = entry, :input_received, _plugin_id),
    do: {:ok, %{entry | data: %{data | input_id: nil}}}

  defp owned(%{data: %{target: :run}}, :stop_requested, _plugin_id), do: {:error, :stops_the_run}

  defp owned(%{data: data} = entry, :stop_requested, _plugin_id),
    do: {:ok, %{entry | data: %{data | stop_id: nil}}}

  defp owned(_entry, :call_finished, _plugin_id), do: {:error, :not_a_plugins_result}

  defp owned(_entry, type, _plugin_id) when type in [:configured, :branched],
    do: {:error, :only_the_kernel}

  defp owned(entry, _type, _plugin_id), do: {:ok, entry}

  defp from_app(%Entry{type: type, data: data} = entry) when type in [:custom, :assigned],
    do: %{entry | data: %{data | by: :app, beside: nil}}

  defp from_app(entry), do: entry
end
