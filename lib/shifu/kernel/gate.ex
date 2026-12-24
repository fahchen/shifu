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

  # The original, and the custom entries around it in the order of the Tape.
  @typep prepared :: {[Entry.t()], Entry.t(), [Entry.t()]}

  @doc "Takes an entry through the plugins and adds it, with their custom entries."
  @spec put(Draft.t(), Entry.t()) :: result()
  def put(%Draft{state: state} = draft, %Entry{} = entry) do
    entry = %{entry | position: nil, at: nil, mark: nil}

    with :ok <- registered(state, entry),
         {:ok, {_before, prepared, _after} = group} <- prepare(state, entry),
         :ok <- valid_args(state, prepared),
         :ok <- check(state, group) do
      put_all(draft, group(draft, group))
    else
      {:crash, crash} -> crashed(draft, crash, &put(&1, entry))
      {:hold, reason, prepared} -> {:hold, reason, prepared}
      {:deny, reason, prepared} -> deny(draft, prepared, reason)
    end
  end

  @doc """
  Asks whether a call that is on the Tape already may run again.

  Plugins recognize it by its position. It is only checked: nothing about it can
  change any more.
  """
  @spec ask_retry(Draft.t(), Entry.t()) ::
          {:ok, Draft.t()}
          | {:hold, term()}
          | {:deny, term()}
          | {:crash, PluginCrash.t(), Draft.t()}
  def ask_retry(%Draft{state: state} = draft, %Entry{position: position} = entry)
      when is_integer(position) do
    case check(state, {[], entry, []}) do
      :ok -> {:ok, draft}
      {:crash, crash} -> crashed(draft, crash, &ask_retry(&1, entry))
      {verdict, reason, _entry} -> {verdict, reason}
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
    |> Enum.reduce_while({:ok, {[], entry, []}}, fn plugin, {:ok, {before, entry, later}} ->
      case prepare(state, plugin, %{entry | mark: make_ref()}) do
        {:ok, {new_before, entry, new_later}} ->
          {:cont, {:ok, {before ++ new_before, entry, new_later ++ later}}}

        crash ->
          {:halt, crash}
      end
    end)
  end

  defp prepare(state, plugin, entry) do
    with {:ok, answer} <- call(state, plugin, :prepare_entry, entry),
         do: split(plugin, entry, answer)
  end

  # Anything but the original once and custom entries is a mistake of the plugin.
  # The mark tells the original from a copy.
  defp split(plugin, entry, answer) do
    {before, rest} = answer |> List.wrap() |> Enum.split_while(&(not original?(&1, entry)))

    with [original | later] <- rest,
         true <- Rules.well_formed?(original) and Rules.same_identity?(original, entry),
         true <- Enum.all?(before, &custom?/1) and Enum.all?(later, &custom?/1) do
      own = &put_in(%{&1 | position: nil, at: nil}.data.by, plugin.module)
      {:ok, {Enum.map(before, own), %{original | mark: nil}, Enum.map(later, own)}}
    else
      _mistake -> PluginConfig.wrong_answer(plugin, :prepare_entry, {:invalid_answer, answer})
    end
  end

  defp original?(%Entry{mark: mark}, %Entry{mark: mark}), do: true
  defp original?(_other, _entry), do: false

  defp custom?(entry),
    do: Rules.well_formed?(entry) and entry.type == :custom and entry.mark == nil

  defp valid_args(state, %Entry{type: :call_requested, data: data} = entry) do
    {_tool, root} = Map.fetch!(state.config.tools, data.tool)

    case root && validate(data.args, root) do
      nil -> :ok
      {:ok, _valid} -> :ok
      {:error, errors} -> {:deny, {:invalid_args, errors}, entry}
    end
  end

  defp valid_args(_state, _entry), do: :ok

  # The arguments stay as they are, whatever the schema would make of them.
  defp validate(args, root) do
    with {:error, error} <- JSV.validate(args, root, cast: false),
         do: {:error, Enum.flat_map(JSV.normalize_error(error).details, &messages/1)}
  rescue
    # It takes nothing but JSON, so for instance no atoms as keys.
    _error -> {:error, ["the arguments are not JSON"]}
  end

  # That something further inside is wrong is said there.
  defp messages(%{instanceLocation: at, errors: errors}) do
    for %{message: message, kind: kind} <- errors,
        kind not in [:properties, :additionalProperties, :items],
        do: "#{at}: #{message}"
  end

  # Everybody is asked, so that what a plugin says doesn't depend on its place.
  @spec check(State.t(), prepared()) ::
          :ok | {:hold | :deny, term(), Entry.t()} | {:crash, PluginCrash.t()}
  defp check(state, {before, original, later}) do
    holds? = original.type == :call_requested

    entries = Enum.concat([before, [original], later])
    questions = for plugin <- State.plugins(state), entry <- entries, do: {plugin, entry}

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
  defp group(draft, {before, original, later}) do
    beside = Draft.next_position(draft) + length(before)
    custom = &put_in(&1.data.beside, beside)

    Enum.map(before, custom) ++
      State.with_consequences(draft.state, original) ++ Enum.map(later, custom)
  end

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
