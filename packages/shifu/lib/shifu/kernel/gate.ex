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
  alias Shifu.Kernel.Lines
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
          | {:crash, PluginCrash.t()}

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
    entry = complete(state, unwritten(entry))

    with :ok <- registered(state, entry),
         {:ok, [prepared | rest] = group} <-
           prepare(draft, entry, added),
         :ok <- valid_args(state, prepared),
         :ok <- check(draft, group) do
      put_all(draft, [prepared | background(draft, prepared) ++ rest])
    else
      {:crash, crash} -> {:crash, crash}
      {:hold, reason, prepared} -> {:hold, reason, prepared}
      {:deny, reason, prepared} -> deny(draft, prepared, reason)
    end
  end

  # One that the application opens a fork with is of the kernel, not of a tool.
  defp registered(_state, %Entry{data: %{fork: true}}), do: :ok

  defp registered(state, %Entry{type: :call_requested, data: %{tool: tool}} = entry) do
    if is_map_key(state.config.tools, tool), do: :ok, else: {:deny, :not_registered, entry}
  end

  defp registered(_state, _entry), do: :ok

  # What is added comes right after the entry it was added to, before what is left.
  @spec prepare(Draft.t(), Entry.t(), [Entry.t()]) ::
          {:ok, prepared()} | {:crash, PluginCrash.t()}
  defp prepare(draft, entry, added),
    do: prepare_all(draft, [{entry, added}], Draft.next_position(draft), 0, [])

  defp prepare_all(_draft, [], _position, _count, done), do: {:ok, Enum.reverse(done)}

  defp prepare_all(draft, [{entry, added} | left], {line, number} = position, count, done) do
    with {:ok, entry, added, count} <- prepare_one(draft, entry, added, count),
         {:ok, entry} <- revise(draft, entry) do
      added = Enum.map(added, &{put_in(&1.data.beside, position), []})
      next = {line, number + if(background?(entry), do: 2, else: 1)}
      prepare_all(draft, added ++ left, next, count, [entry | done])
    end
  end

  defp prepare_one(%{state: state} = draft, entry, added, count) do
    state
    |> State.plugins(:prepare_entry)
    |> Enum.reduce_while({:ok, entry, added, count}, fn plugin, {:ok, entry, added, count} ->
      by = PluginConfig.id(plugin)

      case ask(draft, plugin, :prepare_entry, entry, &prepared(&1, entry, by, count)) do
        {:ok, {entry, more}} ->
          {:cont, {:ok, complete(state, entry), added ++ more, count + length(more)}}

        crash ->
          {:halt, crash}
      end
    end)
  end

  # Nothing that is added depends on this, so it needn't wait for the others.
  defp revise(%{state: state} = draft, entry) do
    state
    |> State.plugins(:revise_entry)
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, entry}, fn plugin, {:ok, entry} ->
      case ask(draft, plugin, :revise_entry, entry, &revised(&1, entry)) do
        {:ok, entry} -> {:cont, {:ok, complete(state, entry)}}
        crash -> {:halt, crash}
      end
    end)
  end

  defp revised(answer, original),
    do: if(same?(answer, original), do: {:ok, answer}, else: {:error, {:invalid_answer, answer}})

  # `count` is what was added before. Whoever goes over the limit is to blame: there is
  # no telling which of two goes too far.
  defp prepared({entry, added}, original, by, count) when is_list(added) do
    cond do
      not same?(entry, original) or not Enum.all?(added, &may_be_added?/1) ->
        {:error, {:invalid_answer, {entry, added}}}

      count + length(added) > @max_added ->
        {:error, {:too_many_added, @max_added}}

      true ->
        {:ok, {entry, Enum.map(added, &own(&1, by))}}
    end
  end

  defp prepared(entry, original, by, count), do: prepared({entry, []}, original, by, count)

  # The ID is for what the application sends.
  defp own(%Entry{data: data} = entry, plugin_id) do
    %{unwritten(entry) | data: %{data | by: plugin_id, entry_id: nil}}
  end

  # Where and when an entry is written is not for a plugin to say.
  defp unwritten(entry), do: %{entry | line: nil, number: nil, written_at: nil}

  defp same?(entry, original),
    do: Rules.well_formed?(entry) and Rules.same_identity?(entry, original)

  defp may_be_added?(entry),
    do: Rules.well_formed?(entry) and entry.type in [:custom_recorded, :assigns_changed]

  # Before the next plugin looks for a key, and may not find it. Whether a call is in the
  # background is up to the call, and only if it says nothing up to the tool.
  defp complete(_state, %Entry{data: %{fork: true}} = entry), do: entry

  defp complete(state, %Entry{type: :call_requested, data: data} = entry) do
    case Map.fetch(state.config.tools, data.tool) do
      # Whether such a call is in the background is for its arguments to say.
      {:ok, {%{run: kind}, input, _output}} when is_atom(kind) ->
        args = Schema.string_keys(input, data.args)
        data = in_background(data, args, match?(%{"background" => true}, args))
        %{entry | data: Map.put(data, :fork, if(kind == :fork, do: true, else: kind))}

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
         :ok <- known(state, data) do
      :ok
    else
      {:error, errors} -> {:deny, {:invalid_args, errors}, entry}
      {:unknown, reason} -> {:deny, reason, entry}
    end
  end

  defp valid_args(_state, _entry), do: :ok

  # What a model names has to be one of the lists that the application has given.
  defp known(%{session: session}, %{fork: true, args: %{"config" => name}}) do
    if match?(%{forks: %{^name => _list}}, session.configured),
      do: :ok,
      else: {:unknown, {:no_such_config, name}}
  end

  # The schema of a tool of the application may not ask for what the kernel needs.
  defp known(_state, %{fork: kind, args: args})
       when kind in [:continue, :close] and
              (not is_map(args) or not is_map_key(args, "line") or
                 (kind == :continue and not is_map_key(args, "task"))),
       do: {:error, :incomplete}

  # A line only talks to the forks it has opened itself.
  defp known(%{session: %{line: line}, lines: lines}, %{fork: kind, args: %{"line" => fork}})
       when kind in [:continue, :close] do
    case Lines.how(lines, fork) do
      nil -> {:unknown, {:no_such_line, fork}}
      :closed when kind == :continue -> {:unknown, :fork_closed}
      _open -> if(Lines.parent(fork) == line, do: :ok, else: {:unknown, {:no_such_line, fork}})
    end
  end

  defp known(_state, _data), do: :ok

  # Everybody is asked, so that what a plugin says doesn't depend on its place.
  @spec check(Draft.t(), prepared()) ::
          :ok | {:hold | :deny, term(), Entry.t()} | {:crash, PluginCrash.t()}
  defp check(draft, [original | _added] = group) do
    holds? = original.type == :call_requested

    questions =
      for plugin <- State.plugins(draft.state, :check_entry), entry <- group, do: {plugin, entry}

    verdict =
      Enum.reduce_while(questions, :ok, fn {plugin, entry}, verdict ->
        case ask(draft, plugin, :check_entry, entry, &verdict(&1, holds?)) do
          {:ok, answer} -> {:cont, stricter(verdict, answer)}
          crash -> {:halt, crash}
        end
      end)

    case verdict do
      {kind, reason} when kind in [:hold, :deny] -> {kind, reason, original}
      other -> other
    end
  end

  defp verdict(:ok, _holds?), do: {:ok, :ok}
  defp verdict({:hold, _reason} = verdict, true), do: {:ok, verdict}
  defp verdict({:deny, _reason} = verdict, _holds?), do: {:ok, verdict}
  defp verdict(other, _holds?), do: {:error, {:invalid_answer, other}}

  @spec stricter(verdict(), verdict()) :: verdict()
  defp stricter({:deny, _reason} = verdict, _answer), do: verdict
  defp stricter(_verdict, {:deny, _reason} = answer), do: answer
  defp stricter({:hold, _reason} = verdict, _answer), do: verdict
  defp stricter(:ok, answer), do: answer

  defp ask(draft, plugin, callback, entry, check) do
    view = Session.view(draft.state.session, PluginConfig.id(plugin))
    draft.ask.(plugin, callback, [view, entry], check)
  end

  defp background(draft, entry) do
    if background?(entry),
      do: [Entry.call_deferred(Draft.next_position(draft))],
      else: []
  end

  defp background?(%Entry{type: type, data: data}),
    do: type == :call_requested and data.background

  # Whoever sent it gets the reason, so nobody has to find it on the Tape.
  defp deny(_draft, %Entry{type: :call_requested, data: %{source: {from, _id}}}, reason)
       when from in [:app, :call],
       do: {:deny, reason}

  # What was added doesn't come along: it may hold what was denied.
  defp deny(draft, %Entry{type: :call_requested} = entry, reason) do
    id = Draft.next_position(draft)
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
