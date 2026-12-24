defmodule Shifu.Kernel.Round do
  @moduledoc """
  One round: from a message, or a look at what to do next, to a group of
  entries.

  Everything here is a pure function. A round ends with a `Shifu.Kernel.Draft`.
  The caller writes its entries to the Tape as one group and only then takes
  over its state. A draft without entries still carries notices, and what was
  found out about broken plugins.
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
    * `{:crash, crash}` - a plugin broke. The message can be sent again later.
  """
  @type refusal ::
          {:error, Rules.violation()} | {:rejected, term()} | {:crash, PluginCrash.t()}

  @typedoc "A call that a plugin proposed and another one holds."
  @type held :: %{plugin: module(), entry: Entry.t(), reason: term()}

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

  That is an input or a custom entry of the application, a move to the
  background, or the result of a call. Plugins are asked about it. A stop goes
  through `force/3` instead.
  """
  @spec take(State.t(), Entry.t(), DateTime.t()) :: {:ok | refusal(), Draft.t()}
  def take(%State{} = state, %Entry{} = entry, at) do
    draft = Draft.new(state, at)

    with :ok <- Rules.check(state.session, entry),
         {:ok, draft} <- Gate.put(draft, from_app(entry)) do
      {:ok, draft}
    else
      {:error, violation} -> {{:error, violation}, draft}
      {:deny, reason} -> {{:rejected, reason}, draft}
      {:crash, crash, crashed} -> {{:crash, crash}, Draft.drop(crashed, state)}
    end
  end

  @doc """
  Adds entries nobody can prevent: a stop, and what the kernel itself writes.

  The caller has checked them against the rules. A stop ends the calls that give
  up their results to it, see `Shifu.Kernel.State.with_consequences/2`.
  """
  @spec force(State.t(), [Entry.t()], DateTime.t()) :: Draft.t()
  def force(%State{} = state, entries, at) do
    Enum.reduce(entries, Draft.new(state, at), fn entry, draft ->
      draft.state
      |> State.with_consequences(entry)
      |> Enum.reduce(draft, &Draft.force(&2, &1))
    end)
  end

  @doc """
  Decides what to do next.

  A Run that is being stopped ends here once its foreground calls are finished.
  Otherwise plugins are asked in order, and the first one with an answer
  decides. If its proposal is denied as a whole, the next one is asked.
  """
  @spec next(State.t(), DateTime.t()) :: {:write, Draft.t()} | {:idle, idle(), Draft.t()}
  def next(%State{session: session} = state, at) do
    draft = Draft.new(state, at)

    cond do
      Plugin.stopping?(session) -> finish_stopped(draft)
      State.blocked(state) != nil -> {:idle, @idle, draft}
      true -> ask(draft, State.plugins(state))
    end
  end

  defp finish_stopped(draft) do
    entry = Entry.run_finished(:stopped)

    case Rules.check(draft.state.session, entry) do
      :ok -> {:write, Draft.force(draft, entry)}
      {:error, :busy} -> {:idle, @idle, draft}
    end
  end

  defp ask(draft, []), do: {:idle, @idle, draft}

  defp ask(draft, [plugin | later]) do
    view = Session.view(draft.state.session, plugin.module)

    case PluginConfig.call(plugin, :next_step, [view]) do
      {:ok, :pass} ->
        ask(draft, later)

      {:ok, {:wait, reason}} ->
        {:idle, %{@idle | wait: reason}, draft}

      {:ok, {:wait, reason, [after: ms]}} when is_integer(ms) and ms > 0 ->
        {:idle, %{@idle | wait: reason, after: ms}, draft}

      {:ok, {:propose, [_first | _rest] = entries}} ->
        propose(draft, plugin, later, entries)

      {:ok, other} ->
        {:crash, crash} = PluginConfig.wrong_answer(plugin, :next_step, {:invalid_answer, other})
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
      {:crash, crash, crashed} -> give_up(crashed, draft.state, crash, later)
    end
  end

  defp add(draft, plugin, entry) do
    with {:ok, entry} <- owned(entry, plugin),
         :ok <- Rules.check(draft.state.session, entry) do
      put(draft, plugin, entry)
    else
      {:error, reason} ->
        {:crash, crash} =
          PluginConfig.wrong_answer(plugin, :next_step, {:invalid_proposal, reason, entry})

        {:crash, crash, Draft.crashed(draft, crash)}
    end
  end

  # A call nobody could be asked about is held. Everything else that goes wrong
  # takes the whole proposal with it.
  defp put(draft, plugin, entry) do
    case Gate.put(draft, entry) do
      {:hold, reason, entry} ->
        {:hold, %{plugin: plugin.module, entry: entry, reason: reason}, draft}

      {:crash, %PluginCrash{callback: :before_append} = crash, crashed}
      when entry.type == :call_requested ->
        kept = %{draft | notices: crashed.notices}
        {:hold, %{plugin: plugin.module, entry: entry, reason: {:plugin_crashed, crash}}, kept}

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
      do: owned(entry, entry.type, plugin.module),
      else: {:error, :malformed}
  end

  defp owned(%{data: %{source: nil} = data} = entry, :call_requested, module),
    do: {:ok, %{entry | data: %{data | source: module}}}

  defp owned(%{data: data} = entry, :custom, module),
    do: {:ok, %{entry | data: %{data | by: module, beside: nil, entry_id: nil}}}

  defp owned(%{data: data} = entry, :input_received, _module),
    do: {:ok, %{entry | data: %{data | input_id: nil}}}

  defp owned(%{data: %{target: :run}}, :stop_requested, _module), do: {:error, :stops_the_run}

  defp owned(%{data: data} = entry, :stop_requested, _module),
    do: {:ok, %{entry | data: %{data | stop_id: nil}}}

  defp owned(_entry, :call_finished, _module), do: {:error, :not_a_plugins_result}
  defp owned(entry, _type, _module), do: {:ok, entry}

  defp from_app(%Entry{type: :custom, data: data} = entry),
    do: %{entry | data: %{data | by: :app, beside: nil}}

  defp from_app(entry), do: entry
end
