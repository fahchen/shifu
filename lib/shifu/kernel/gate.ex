defmodule Shifu.Kernel.Gate do
  @moduledoc """
  Takes an entry through the plugins, and adds what comes of it to a draft.

  First every plugin prepares it, then the kernel checks the arguments of a call,
  then every plugin checks what would be written. So nothing changes any more
  once somebody has let it pass.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.Schema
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

  # The entry, and the custom entries that plugins add to it.
  @typep prepared :: {Entry.t(), [Entry.t()]}

  @doc "Takes an entry through the plugins and adds it, with their custom entries."
  @spec put(Draft.t(), Entry.t()) :: result()
  def put(%Draft{state: state} = draft, %Entry{} = entry) do
    entry = %{entry | position: nil, written_at: nil}

    with :ok <- registered(state, entry),
         {:ok, {prepared, _added} = group} <- prepare(state, entry),
         :ok <- valid_args(state, prepared),
         :ok <- check(state, group) do
      put_all(draft, group(draft, group))
    else
      {:crash, crash} -> crashed(draft, crash, &put(&1, entry))
      {:hold, reason, prepared} -> {:hold, reason, prepared}
      {:deny, reason, prepared} -> deny(draft, prepared, reason)
    end
  end

  # Without a plugin that may be skipped, the entry starts from the beginning.
  defp crashed(draft, crash, again) do
    crashed = Draft.crashed(draft, crash)
    if Draft.skippable?(draft, crash), do: again.(crashed), else: {:crash, crash, crashed}
  end

  defp registered(state, %Entry{type: :call_requested, data: %{tool: tool}} = entry) do
    if is_map_key(state.config.tools, tool), do: :ok, else: {:deny, :not_registered, entry}
  end

  defp registered(_state, _entry), do: :ok

  @spec prepare(State.t(), Entry.t()) :: {:ok, prepared()} | {:crash, PluginCrash.t()}
  defp prepare(state, entry) do
    state
    |> State.plugins()
    |> Enum.reduce_while({:ok, {entry, []}}, fn plugin, {:ok, {entry, added}} ->
      case prepare(state, plugin, entry) do
        {:ok, {entry, more}} -> {:cont, {:ok, {entry, added ++ more}}}
        crash -> {:halt, crash}
      end
    end)
  end

  defp prepare(state, plugin, entry) do
    with {:ok, answer} <- call(state, plugin, :prepare_entry, entry),
         do: split(plugin, entry, answer)
  end

  defp split(plugin, original, {entry, added}) when is_list(added) do
    if same?(entry, original) and Enum.all?(added, &custom?/1) do
      {:ok, {entry, Enum.map(added, &own(&1, plugin.module))}}
    else
      PluginConfig.wrong_answer(plugin, :prepare_entry, {:invalid_answer, {entry, added}})
    end
  end

  defp split(plugin, original, entry), do: split(plugin, original, {entry, []})

  # The ID is for what the application sends.
  defp own(%Entry{data: data} = entry, module) do
    %{entry | position: nil, written_at: nil, data: %{data | by: module, entry_id: nil}}
  end

  defp same?(entry, original),
    do: Rules.well_formed?(entry) and Rules.same_identity?(entry, original)

  defp custom?(entry), do: Rules.well_formed?(entry) and entry.type == :custom

  defp valid_args(state, %Entry{type: :call_requested, data: data} = entry) do
    {_tool, input, _output} = Map.fetch!(state.config.tools, data.tool)

    with {:error, errors} <- Schema.check_input(input, data.args),
         do: {:deny, {:invalid_args, errors}, entry}
  end

  defp valid_args(_state, _entry), do: :ok

  # Everybody is asked, so that what a plugin says doesn't depend on its place.
  @spec check(State.t(), prepared()) ::
          :ok | {:hold | :deny, term(), Entry.t()} | {:crash, PluginCrash.t()}
  defp check(state, {original, added}) do
    holds? = original.type == :call_requested

    questions =
      for plugin <- State.plugins(state), entry <- [original | added], do: {plugin, entry}

    verdict =
      Enum.reduce_while(questions, :ok, fn {plugin, entry}, verdict ->
        with {:ok, answer} <- call(state, plugin, :check_entry, entry),
             {:ok, answer} <- verdict(plugin, answer, holds?) do
          {:cont, stricter(verdict, answer)}
        else
          {:crash, crash} -> {:halt, {:crash, crash}}
        end
      end)

    case verdict do
      {kind, reason} when kind in [:hold, :deny] -> {kind, reason, original}
      other -> other
    end
  end

  defp verdict(_plugin, :ok, _holds?), do: {:ok, :ok}
  defp verdict(_plugin, {:hold, _reason} = verdict, true), do: {:ok, verdict}
  defp verdict(_plugin, {:deny, _reason} = verdict, _holds?), do: {:ok, verdict}

  defp verdict(plugin, other, _holds?),
    do: PluginConfig.wrong_answer(plugin, :check_entry, {:invalid_answer, other})

  @spec stricter(verdict(), verdict()) :: verdict()
  defp stricter({:deny, _reason} = verdict, _answer), do: verdict
  defp stricter(_verdict, {:deny, _reason} = answer), do: answer
  defp stricter({:hold, _reason} = verdict, _answer), do: verdict
  defp stricter(:ok, answer), do: answer

  defp call(state, plugin, callback, entry),
    do: PluginConfig.call(plugin, callback, [Session.view(state.session, plugin.module), entry])

  # What is written if everybody lets it pass.
  defp group(draft, {original, added}) do
    position = Draft.next_position(draft)
    added = Enum.map(added, &put_in(&1.data.beside, position))
    Enum.concat([[original], background(draft.state, original, position), added])
  end

  # The Session doesn't wait for some tools.
  defp background(state, %Entry{type: :call_requested, data: data}, position) do
    {tool, _input, _output} = Map.fetch!(state.config.tools, data.tool)
    if tool.background, do: [Entry.call_deferred(position)], else: []
  end

  defp background(_state, _entry, _position), do: []

  # Custom entries don't come along: they may hold what was denied.
  defp deny(draft, %Entry{type: :call_requested} = entry, reason) do
    position = Draft.next_position(draft)
    put_all(draft, [entry, Entry.call_finished(position, :denied, reason)])
  end

  defp deny(draft, %Entry{type: :call_finished, data: %{outcome: outcome} = data}, reason)
       when outcome in [:ok, :error] do
    value = %{was: outcome, reason: reason}
    put_all(draft, [Entry.call_finished(data.call_id, :result_denied, value)])
  end

  # Still unknown, but why is not for everybody.
  defp deny(draft, %Entry{type: :call_finished, data: %{outcome: :unknown} = data}, reason),
    do: put_all(draft, [Entry.call_finished(data.call_id, :unknown, {:denied, reason})])

  defp deny(draft, %Entry{type: :call_finished} = entry, _reason), do: put_all(draft, [entry])
  defp deny(_draft, _entry, reason), do: {:deny, reason}

  defp put_all(draft, entries) do
    Enum.reduce_while(entries, {:ok, draft}, fn entry, {:ok, draft} ->
      case Draft.put(draft, entry) do
        {:ok, draft} -> {:cont, {:ok, draft}}
        crash -> {:halt, crash}
      end
    end)
  end
end
