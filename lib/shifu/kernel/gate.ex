defmodule Shifu.Kernel.Gate do
  @moduledoc """
  Asks the plugins about an entry, and adds what comes of it to a draft.

  See `c:Shifu.Plugin.before_append/2` for what a plugin may answer.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.State
  alias Shifu.PluginCrash
  alias Shifu.Session

  @typedoc """
  What came of an entry.

  With `:hold` and `:deny` nothing was added. A denied call or result is `:ok`:
  that it was denied is written.
  """
  @type result ::
          {:ok, Draft.t()}
          | {:hold, reason :: term(), Entry.t()}
          | {:deny, reason :: term()}
          | {:crash, PluginCrash.t(), Draft.t()}

  @typep verdict :: :ok | {:hold, term()} | {:deny, term()}

  @doc "Asks about an entry and adds it, with the extras of the plugins."
  @spec put(Draft.t(), Entry.t()) :: result()
  def put(%Draft{state: state} = draft, %Entry{} = entry) do
    position = Draft.next_position(draft)

    with {verdict, entry, extras} <- ask(state, unmarked(entry), State.plugins(state)),
         {:ok, group} <- group(state, position, entry, verdict),
         {:ok, draft} <- put_all(draft, group) do
      put_extras(draft, extras, position)
    else
      {:crash, crash} -> {:crash, crash, Draft.crashed(draft, crash)}
      {:broken, crash} -> {:crash, crash, draft}
      other -> other
    end
  end

  @doc """
  Asks whether a call that is on the Tape already may run again.

  Plugins recognize it by its position. Nothing is written, so rewrites and
  extras don't count.
  """
  @spec ask_retry(Draft.t(), Entry.t()) ::
          {:ok, Draft.t()}
          | {:hold, term()}
          | {:deny, term()}
          | {:crash, PluginCrash.t(), Draft.t()}
  def ask_retry(%Draft{state: state} = draft, %Entry{position: position} = entry)
      when is_integer(position) do
    case ask(state, entry, State.plugins(state)) do
      {:crash, crash} -> {:crash, crash, Draft.crashed(draft, crash)}
      {:broken, crash} -> {:crash, crash, draft}
      {:ok, _entry, _extras} -> {:ok, draft}
      {verdict, _entry, _extras} -> verdict
    end
  end

  # One pass in the order of the plugins. Each extra comes with the plugins that
  # are asked about it, the ones after the plugin that added it.
  defp ask(state, entry, plugins),
    do: ask(state, %{entry | mark: make_ref()}, plugins, :ok, [])

  defp ask(_state, entry, [], verdict, extras), do: {verdict, %{entry | mark: nil}, extras}

  defp ask(state, entry, [plugin | later], verdict, extras) do
    case answer(state, plugin, entry) do
      {:ok, entry, new} ->
        new = Enum.map(new, &{put_in(&1.data.by, plugin.module), later})
        ask(state, entry, later, verdict, extras ++ new)

      {crash, _crash} = stop when crash in [:crash, :broken] ->
        stop

      answer ->
        ask(state, entry, later, stricter(verdict, answer), extras)
    end
  end

  defp answer(state, plugin, entry) do
    if State.broken?(state, plugin) do
      {:broken, Map.fetch!(state.broken, plugin.module)}
    else
      view = Session.view(state.session, plugin.module)

      case PluginConfig.call(plugin, :before_append, [view, entry]) do
        {:ok, answer} -> check(answer, plugin, entry)
        {:crash, crash} -> {:crash, crash}
      end
    end
  end

  # Anything but the original first, then only custom entries, is a mistake of
  # the plugin. The mark tells the original from a copy.
  defp check({:ok, [%Entry{mark: mark} = original | extras]}, plugin, %Entry{mark: mark} = entry) do
    cond do
      not Rules.well_formed?(original) or not Rules.same_identity?(original, entry) ->
        wrong(plugin, {:changed_identity, original})

      not Enum.all?(extras, &extra?/1) ->
        wrong(plugin, {:invalid_extras, extras})

      true ->
        {:ok, original, Enum.map(extras, &unmarked/1)}
    end
  end

  defp check({:ok, entries}, plugin, _entry) when is_list(entries),
    do: wrong(plugin, {:original_not_first, entries})

  defp check({:ok, %Entry{} = original}, plugin, entry),
    do: check({:ok, [original]}, plugin, entry)

  defp check({:hold, reason}, _plugin, %Entry{type: :call_requested}), do: {:hold, reason}
  defp check({:hold, reason}, plugin, _entry), do: wrong(plugin, {:hold_not_allowed, reason})
  defp check({:deny, reason}, _plugin, _entry), do: {:deny, reason}
  defp check(other, plugin, _entry), do: wrong(plugin, {:invalid_answer, other})

  defp extra?(entry),
    do: Rules.well_formed?(entry) and entry.type == :custom and entry.mark == nil

  defp wrong(plugin, reason), do: PluginConfig.wrong_answer(plugin, :before_append, reason)

  @spec stricter(verdict(), verdict()) :: verdict()
  defp stricter({:deny, _reason} = verdict, _answer), do: verdict
  defp stricter(_verdict, {:deny, _reason} = answer), do: answer
  defp stricter({:hold, _reason} = verdict, _answer), do: verdict
  defp stricter(:ok, answer), do: answer

  # What is written for an entry, given the verdict.
  defp group(state, position, %Entry{type: :call_requested} = entry, :ok) do
    if is_map_key(state.config.executors, entry.data.executor),
      do: {:ok, [entry]},
      else: {:ok, [entry, Entry.call_finished(position, :error, :not_registered)]}
  end

  defp group(state, _position, entry, :ok), do: {:ok, State.with_consequences(state, entry)}
  defp group(_state, _position, entry, {:hold, reason}), do: {:hold, reason, entry}

  defp group(_state, position, %Entry{type: :call_requested} = entry, {:deny, reason}),
    do: {:ok, [entry, Entry.call_finished(position, :error, {:denied, reason})]}

  defp group(_state, _position, %Entry{type: :call_finished} = entry, {:deny, reason}),
    do: {:ok, [Entry.call_finished(entry.data.call_id, :error, {:result_denied, reason})]}

  defp group(_state, _position, _entry, {:deny, reason}), do: {:deny, reason}

  defp put_all(draft, entries) do
    Enum.reduce_while(entries, {:ok, draft}, fn entry, {:ok, draft} ->
      case Draft.put(draft, entry) do
        {:ok, draft} -> {:cont, {:ok, draft}}
        crash -> {:halt, crash}
      end
    end)
  end

  defp put_extras(draft, extras, beside) do
    Enum.reduce_while(extras, {:ok, draft}, fn {extra, later}, {:ok, draft} ->
      case put_extra(draft, put_in(extra.data.beside, beside), later) do
        {:ok, draft} -> {:cont, {:ok, draft}}
        crash -> {:halt, crash}
      end
    end)
  end

  # A denied extra is left out, the original stays. The original may just have
  # broken a plugin that is skipped from here on.
  defp put_extra(draft, extra, later) do
    later = Enum.filter(State.plugins(draft.state), &(&1 in later))

    case ask(draft.state, extra, later) do
      {:ok, extra, []} -> Draft.put(draft, extra)
      {:ok, _extra, [{more, _later} | _others]} -> extra_of_extra(draft, more)
      {{:deny, _reason}, _extra, _extras} -> {:ok, draft}
      {:crash, crash} -> {:crash, crash, Draft.crashed(draft, crash)}
    end
  end

  defp extra_of_extra(draft, extra) do
    {:crash, crash} =
      PluginConfig.wrong_answer(
        %PluginConfig{module: extra.data.by},
        :before_append,
        {:extra_of_extra, extra}
      )

    {:crash, crash, Draft.crashed(draft, crash)}
  end

  defp unmarked(entry), do: %{entry | position: nil, at: nil, mark: nil}
end
