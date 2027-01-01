defmodule Shifu.Kernel.Group do
  @moduledoc """
  One group of entries: from a message, or a look at what to do next, to what is to
  be written.

  It begins with an empty `Shifu.Kernel.Draft`, which says how plugins are asked, and
  ends with one that has the entries. The caller writes them to the Tape together and
  only then takes over the state. A draft without entries still carries notices.

  If a plugin breaks, that is the answer, and the draft has no entries. Whoever asks a
  plugin has tried that again by then, see `t:Shifu.Kernel.Draft.ask/0`.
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
    * `{:crash, crash}` - a plugin broke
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
  Takes an entry that came from outside. An input or a call opens a Run if there is none, of
  that `kind`. A move to the foreground opens a Run of kind `:call` if there is none.

  That is an input, a call or another entry of the application, a move to the
  background or foreground, or the result of a call, with the values that the tool
  has `added` for `assigns`. Plugins are asked about it. A stop goes through
  `Shifu.Kernel.Runtime.force/2` instead.
  """
  @spec take(Draft.t(), Entry.t(), [Entry.t()], Entry.kind()) :: {:ok | refusal(), Draft.t()}
  def take(%Draft{} = draft, %Entry{} = entry, added \\ [], kind \\ :call) do
    with {:ok, opened} <- open_for(draft, entry, kind),
         :ok <- Rules.check(opened.state.session, entry),
         {:ok, written} <- put_all(opened, from_app(entry), added) do
      {:ok, written}
    else
      {:error, violation} -> {{:error, violation}, draft}
      {:deny, reason} -> {{:rejected, reason}, draft}
      {:hold, reason, _entry} -> {{:held, reason}, draft}
      {:crash, crash} -> {{:crash, crash}, draft}
    end
  end

  defp open_for(%{state: %{session: %{run: nil} = session}} = draft, %{type: type} = entry, kind)
       when type in [:input_received, :call_requested] do
    if Session.find_duplicate(session, entry) != nil or Session.background?(session, entry),
      do: {:ok, draft},
      else: Draft.open_run(draft, kind)
  end

  defp open_for(
         %{state: %{session: %{run: nil, calls: calls}}} = draft,
         %{type: :call_awaited, data: %{call_id: id}},
         _kind
       ) do
    if match?(%{^id => %{mode: :background, outcome: nil, stopping: false}}, calls),
      do: Draft.open_run(draft, :call),
      else: {:ok, draft}
  end

  defp open_for(draft, _entry, _kind), do: {:ok, draft}

  @doc """
  Decides what to do next.

  Plugins are asked in order, and the first one with an answer decides. If its
  proposal is denied as a whole or isn't allowed, the next one is asked. None is
  while the Run is being stopped.

  A call that is proposed without a Run opens one for it. If no plugin has anything to
  propose or to wait for, and no foreground call is open, the Run is over.

  With `{:fail, reason}` nothing is written yet: the caller has the Run end.
  """
  @spec next(Draft.t()) ::
          {:write | {:fail, term()} | {:idle, idle()} | {:crash, PluginCrash.t()}, Draft.t()}
  def next(%Draft{state: state} = draft) do
    plugins = if Plugin.stopping?(state.session), do: [], else: State.plugins(state, :propose)
    ask(draft, plugins)
  end

  defp ask(%{state: %{session: %{run: %{id: id, stopping: false}} = session}} = draft, []) do
    if Plugin.busy?(session),
      do: {{:idle, @idle}, draft},
      else: write(draft, Draft.put(draft, Entry.run_finished(id, :completed)))
  end

  defp ask(draft, []), do: {{:idle, @idle}, draft}

  defp ask(draft, [plugin | later]) do
    view = Session.view(draft.state.session, PluginConfig.id(plugin))

    case draft.ask.(plugin, :propose, [view], &proposal/2) do
      {:ok, :pass} -> ask(draft, later)
      {:ok, {:wait, reason, ms}} -> {{:idle, %{@idle | wait: reason, after: ms}}, draft}
      {:ok, :run} -> write(draft, Draft.open_run(draft, :model))
      {:ok, {:fail, _reason} = fail} -> {fail, draft}
      {:ok, {:entries, entries}} -> propose(draft, plugin, later, entries)
      {:crash, crash} -> {{:crash, crash}, draft}
    end
  end

  defp write(_before, {:ok, draft}), do: {:write, draft}
  defp write(before, crash), do: {crash, before}

  defp proposal(:run, [%{run: nil}]), do: {:ok, :run}
  defp proposal({:fail, reason}, [%{run: %{}}]), do: {:ok, {:fail, reason}}
  defp proposal(answer, _args), do: proposal(answer)

  defp proposal(:pass), do: {:ok, :pass}
  defp proposal({:ok, []}), do: {:ok, :pass}
  defp proposal({:ok, [_first | _rest] = entries}), do: {:ok, {:entries, entries}}
  defp proposal({:wait, reason}), do: {:ok, {:wait, reason, nil}}

  defp proposal({:wait, reason, [after: ms]}) when is_integer(ms),
    do: {:ok, {:wait, reason, max(ms, 1)}}

  defp proposal(other), do: {:error, {:invalid_answer, other}}

  defp propose(draft, plugin, later, entries) do
    call = Enum.find(entries, &match?(%Entry{type: :call_requested}, &1))

    case if(call, do: open_for(draft, call, :call), else: {:ok, draft}) do
      {:ok, opened} -> propose(draft, opened, plugin, later, entries)
      crash -> {crash, draft}
    end
  end

  # If all calls are held, a Run that was opened for them is written and waits with them.
  defp propose(draft, opened, plugin, later, entries) do
    result =
      Enum.reduce_while(entries, {opened, []}, fn entry, {draft, held} ->
        case add(draft, plugin, entry) do
          {:ok, draft} -> {:cont, {draft, held}}
          {:hold, held_call, draft} -> {:cont, {draft, [held_call | held]}}
          stop -> {:halt, stop}
        end
      end)

    case result do
      {%Draft{entries: [_first | _rest]} = written, _held} -> {:write, written}
      {%Draft{} = empty, held} -> {{:idle, %{@idle | held: Enum.reverse(held)}}, empty}
      {:deny, _reason} -> ask(draft, later)
      {:invalid, _reason, _entry} = mistake -> ask(invalid(draft, plugin, mistake), later)
      {:crash, crash} -> {{:crash, crash}, draft}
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

  # Everything that goes wrong takes the whole proposal with it.
  defp put(draft, plugin, entry) do
    with {:hold, reason, entry} <- put_all(draft, entry),
         do: {:hold, %{plugin: PluginConfig.id(plugin), entry: entry, reason: reason}, draft}
  end

  # What a call has asked for from inside moves with it, or none does.
  defp put_all(draft, entry, added \\ [])

  defp put_all(draft, %{type: type, data: %{call_id: id}} = entry, added)
       when type in [:call_deferred, :call_awaited] do
    with {:ok, moved} <- Gate.put(draft, entry, added) do
      session = moved.state.session
      mode = if type == :call_deferred, do: :foreground, else: :background

      inner =
        for id <- Session.inside(session, id),
            %{mode: ^mode, stopping: false} <- [session.calls[id]],
            do: %{entry | data: %{call_id: id, meta: %{}}}

      put_each(moved, inner)
    end
  end

  defp put_all(draft, entry, added), do: Gate.put(draft, entry, added)

  defp put_each(draft, []), do: {:ok, draft}

  defp put_each(draft, [entry | later]),
    do: with({:ok, draft} <- Gate.put(draft, entry), do: put_each(draft, later))

  # What a plugin may propose, with the fields that say where it comes from.
  defp owned(entry, plugin) do
    if Rules.well_formed?(entry),
      do: owned(entry, entry.type, PluginConfig.id(plugin)),
      else: {:error, :malformed}
  end

  # A plugin has no way to open a fork.
  defp owned(%{data: %{fork: _fork}}, :call_requested, _plugin_id),
    do: {:error, :only_the_kernel}

  defp owned(%{data: %{source: nil} = data} = entry, :call_requested, plugin_id),
    do: {:ok, %{entry | data: %{data | source: plugin_id}}}

  # Or it would use up an ID of the application, or pass for another call.
  defp owned(%{data: %{source: {from, _id}}}, :call_requested, _plugin_id)
       when from in [:app, :call],
       do: {:error, :not_the_application}

  defp owned(%{data: data} = entry, type, plugin_id)
       when type in [:custom_recorded, :assigns_changed],
       do: {:ok, %{entry | data: %{data | by: plugin_id, beside: nil, entry_id: nil}}}

  defp owned(%{data: %{source: source} = data} = entry, :input_received, plugin_id)
       when is_binary(source) or is_nil(source),
       do: {:ok, %{entry | data: %{data | input_id: nil, source: source || plugin_id}}}

  defp owned(%{data: %{target: :run}}, :stop_requested, _plugin_id), do: {:error, :stops_the_run}

  defp owned(%{data: data} = entry, :stop_requested, _plugin_id),
    do: {:ok, %{entry | data: %{data | stop_id: nil}}}

  defp owned(_entry, :call_finished, _plugin_id), do: {:error, :not_a_plugins_result}

  defp owned(_entry, type, _plugin_id)
       when type in [
              :call_awaited,
              :run_started,
              :run_restarted,
              :run_finished,
              :session_closed,
              :plugins_changed,
              :fork_started,
              :thread_rewound,
              :fork_reported,
              :fork_closed
            ],
       do: {:error, :only_the_kernel}

  defp owned(entry, _type, _plugin_id), do: {:ok, entry}

  defp from_app(%Entry{type: type, data: data} = entry)
       when type in [:custom_recorded, :assigns_changed],
       do: %{entry | data: %{data | by: :app, beside: nil}}

  defp from_app(entry), do: entry
end
