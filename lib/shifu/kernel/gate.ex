defmodule Shifu.Kernel.Gate do
  @moduledoc """
  Takes an entry through the plugins, and adds what comes of it to a draft.

  First every plugin prepares it, then those that revise entries do so in the
  reverse order, and all of that again for whatever was added to it. Then the kernel
  checks the arguments of a call, then every plugin checks what would be written. So
  nothing changes any more once somebody has let it pass.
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

  With `:hold` and `:deny` nothing was added. A denied result is `:ok`, and so is a
  denied call unless the application sent it: that it was denied is written.
  """
  @type result ::
          {:ok, Draft.t()}
          | {:hold, reason :: term(), Entry.t()}
          | {:deny, reason :: term()}
          | {:crash, PluginCrash.t(), Draft.t()}

  @typep verdict :: :ok | {:hold, term()} | {:deny, term()}

  # The entry, and what plugins add to it or came with it, in the order of the
  # Tape.
  @typep prepared :: [Entry.t(), ...]

  # Far more than plugins need that don't add to each other's entries forever.
  @max_added 100

  @doc """
  Takes an entry through the plugins and adds it, with what they add to it.

  `added` came along with the entry, before any plugin saw it.
  """
  @spec put(Draft.t(), Entry.t(), [Entry.t()]) :: result()
  def put(%Draft{state: state} = draft, %Entry{} = entry, added \\ []) do
    entry = complete(state, %{entry | position: nil, written_at: nil})

    with :ok <- registered(state, entry),
         {:ok, [prepared | rest] = group} <-
           prepare(state, entry, added, Draft.next_number(draft)),
         :ok <- valid_args(state, prepared),
         :ok <- check(state, group) do
      put_all(draft, [prepared | background(draft, prepared) ++ rest])
    else
      {:crash, crash} -> crashed(draft, crash, &put(&1, entry, added))
      {:hold, reason, prepared} -> {:hold, reason, prepared}
      {:deny, reason, prepared} -> deny(draft, prepared, reason)
    end
  end

  # Without a plugin that may be skipped, the entry starts from the beginning.
  defp crashed(draft, crash, again) do
    crashed = Draft.crashed(draft, crash)
    if Draft.skippable?(draft, crash), do: again.(crashed), else: {:crash, crash, crashed}
  end

  # A call that opens a branch is of the kernel, not of a tool.
  defp registered(_state, %Entry{data: %{fork: true}}), do: :ok

  defp registered(state, %Entry{type: :call_requested, data: %{tool: tool}} = entry) do
    if is_map_key(state.config.tools, tool), do: :ok, else: {:deny, :not_registered, entry}
  end

  defp registered(_state, _entry), do: :ok

  # What is added comes right after the entry it was added to, before what is left.
  @spec prepare(State.t(), Entry.t(), [Entry.t()], Entry.line_number()) ::
          {:ok, prepared()} | {:crash, PluginCrash.t()}
  defp prepare(state, entry, added, number),
    do: prepare_all(state, [{entry, added}], number, 0, [])

  defp prepare_all(_state, [], _number, _count, done), do: {:ok, Enum.reverse(done)}

  defp prepare_all(state, [{entry, added} | left], number, count, done) do
    with {:ok, entry, added, count} <- prepare_one(state, entry, added, count),
         {:ok, entry} <- revise(state, entry) do
      added = Enum.map(added, &{put_in(&1.data.beside, number), []})
      number = number + if(background?(entry), do: 2, else: 1)
      prepare_all(state, added ++ left, number, count, [entry | done])
    end
  end

  defp prepare_one(state, entry, added, count) do
    state
    |> State.plugins(:prepare_entry)
    |> Enum.reduce_while({:ok, entry, added, count}, fn plugin, {:ok, entry, added, count} ->
      with {:ok, answer} <- call(state, plugin, :prepare_entry, entry),
           {:ok, entry, more} <- split(plugin, entry, answer),
           {:ok, count} <- count(plugin, count + length(more)) do
        {:cont, {:ok, complete(state, entry), added ++ more, count}}
      else
        crash -> {:halt, crash}
      end
    end)
  end

  # Nothing that is added depends on this, so it needn't wait for the others.
  defp revise(state, entry) do
    state
    |> State.plugins(:revise_entry)
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, entry}, fn plugin, {:ok, entry} ->
      with {:ok, answer} <- call(state, plugin, :revise_entry, entry),
           {:ok, entry} <- revised(plugin, entry, answer) do
        {:cont, {:ok, complete(state, entry)}}
      else
        crash -> {:halt, crash}
      end
    end)
  end

  defp revised(plugin, original, answer) do
    if same?(answer, original),
      do: {:ok, answer},
      else: PluginConfig.wrong_answer(plugin, :revise_entry, {:invalid_answer, answer})
  end

  # Whoever goes over it. There is no telling which of two goes too far.
  defp count(plugin, count) when count > @max_added,
    do: PluginConfig.wrong_answer(plugin, :prepare_entry, {:too_many_added, @max_added})

  defp count(_plugin, count), do: {:ok, count}

  defp split(plugin, original, {entry, added}) when is_list(added) do
    if same?(entry, original) and Enum.all?(added, &may_be_added?/1) do
      {:ok, entry, Enum.map(added, &own(&1, PluginConfig.id(plugin)))}
    else
      PluginConfig.wrong_answer(plugin, :prepare_entry, {:invalid_answer, {entry, added}})
    end
  end

  defp split(plugin, original, entry), do: split(plugin, original, {entry, []})

  # The ID is for what the application sends.
  defp own(%Entry{data: data} = entry, plugin_id) do
    %{entry | position: nil, written_at: nil, data: %{data | by: plugin_id, entry_id: nil}}
  end

  defp same?(entry, original),
    do: Rules.well_formed?(entry) and Rules.same_identity?(entry, original)

  defp may_be_added?(entry),
    do: Rules.well_formed?(entry) and entry.type in [:custom, :assigned]

  # Before the next plugin looks for a key, and may not find it. Whether a call is in the
  # background is up to the call, and only if it says nothing up to the tool.
  defp complete(_state, %Entry{data: %{fork: true}} = entry), do: entry

  defp complete(state, %Entry{type: :call_requested, data: data} = entry) do
    case Map.fetch(state.config.tools, data.tool) do
      # Whether such a call is in the background is for its arguments to say.
      {:ok, {%{run: :fork}, input, _output}} ->
        args = Schema.string_keys(input, data.args)
        data = in_background(data, args, match?(%{"background" => true}, args))
        %{entry | data: Map.put(data, :fork, true)}

      {:ok, {tool, input, _output}} ->
        args = Schema.string_keys(input, data.args)
        %{entry | data: in_background(data, args, tool.background)}

      # It never starts.
      :error ->
        %{entry | data: in_background(data, data.args, false)}
    end
  end

  defp complete(_state, entry), do: entry

  defp in_background(%{background: nil} = data, args, default),
    do: %{data | args: args, background: default}

  defp in_background(data, args, _default), do: %{data | args: args}

  # What the application forks with has no schema.
  defp valid_args(_state, %Entry{data: %{fork: true, args: %{text: _text}}}), do: :ok

  defp valid_args(state, %Entry{type: :call_requested, data: data} = entry) do
    {_tool, input, _output} = Map.fetch!(state.config.tools, data.tool)

    with :ok <- Schema.check_input(input, data.args),
         :ok <- known_config(state, data) do
      :ok
    else
      {:error, errors} -> {:deny, {:invalid_args, errors}, entry}
      {:unknown, reason} -> {:deny, reason, entry}
    end
  end

  defp valid_args(_state, _entry), do: :ok

  # What a model names has to be one of the lists that the application has given.
  defp known_config(%{session: session}, %{fork: true, args: %{"config" => name}}) do
    if match?(%{branches: %{^name => _list}}, session.configured),
      do: :ok,
      else: {:unknown, {:no_such_config, name}}
  end

  defp known_config(_state, _data), do: :ok

  # Everybody is asked, so that what a plugin says doesn't depend on its place.
  @spec check(State.t(), prepared()) ::
          :ok | {:hold | :deny, term(), Entry.t()} | {:crash, PluginCrash.t()}
  defp check(state, [original | _added] = group) do
    holds? = original.type == :call_requested

    questions =
      for plugin <- State.plugins(state, :check_entry), entry <- group, do: {plugin, entry}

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

  defp call(state, plugin, callback, entry) do
    view = Session.view(state.session, PluginConfig.id(plugin))
    PluginConfig.call(plugin, callback, [view, entry])
  end

  defp background(draft, entry) do
    if background?(entry),
      do: [Entry.call_deferred(Draft.next_number(draft))],
      else: []
  end

  defp background?(%Entry{type: type, data: data}),
    do: type == :call_requested and data.background

  # Whoever sent it gets the reason, so nobody has to find it on the Tape.
  defp deny(_draft, %Entry{type: :call_requested, data: %{source: {:app, _id}}}, reason),
    do: {:deny, reason}

  # What was added doesn't come along: it may hold what was denied.
  defp deny(draft, %Entry{type: :call_requested} = entry, reason) do
    id = Draft.next_number(draft)
    put_all(draft, [entry, Entry.call_finished(id, :denied, reason)])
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
