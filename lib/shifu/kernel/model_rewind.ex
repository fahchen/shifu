defmodule Shifu.Kernel.ModelRewind do
  @moduledoc """
  The rewind that a tool asks for by returning `{:rewind, to, text}`, see
  `t:Shifu.Tool.run/0`.

  The result of such a call waits until the other calls of the Run have ended.
  Then the line is looked at where it goes back to, and the manager of plugins gets
  the plugins there ready, as for `Shifu.rewind/3`. One group is written: the
  outcome of the call, on the part that is left, `:branched`, the calls open at
  that point as cancelled, and the text as an input. The Run goes on.

  Unlike a stop, this is something plugins have a say in. They are asked about the
  outcome and the text, with the Session as it is before going back: it still
  knows what was read, so secrets are taken out of the text.

  If it can't be done, nothing goes back, and the call fails with the reason.

  An input that the model hasn't seen is never left behind: with one, the reason
  is `:new_input`. Those on the Tape are found when the rewind begins, and
  `new_input?` of the runtime says whether one was written since.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Gate
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Rounds
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Plugin
  alias Shifu.Session

  # Who has a say in the two entries.
  @asked [:prepare_entry, :revise_entry, :check_entry, :apply_entry]

  @typedoc "Where to go back to, and what to say there."
  @type wanted :: {:rewind, non_neg_integer() | :last_input, String.t()}

  @doc "Whether an input is the text a rewind has left."
  @spec input?(term()) :: boolean()
  def input?({:rewind, _branch, _call_id}), do: true
  def input?(_input_id), do: false

  @doc "Whether an entry is an input that no rewind has left."
  @spec from_outside?(Entry.t()) :: boolean()
  def from_outside?(%Entry{type: :input_received, data: %{input_id: id}}), do: not input?(id)
  def from_outside?(%Entry{}), do: false

  @doc """
  Takes the result of a call that wants to go back, and `then` what comes after it.
  """
  @spec due(Runtime.t(), OpenCall.t(), (Runtime.t() -> Runtime.t())) :: Runtime.t()
  def due(%Runtime{rewinding: id} = runtime, %OpenCall{id: id}, then), do: then.(runtime)

  def due(%Runtime{} = runtime, %OpenCall{id: id, result: {_entry, wanted}}, then) do
    case turn(runtime, id, wanted) do
      :go -> look(%{runtime | rewinding: id}, id, wanted, then)
      :wait -> then.(look_again(runtime, id))
      {:error, reason} -> then.(fail(runtime, id, reason))
    end
  end

  # Whether the rewind of a call can start now.
  defp turn(runtime, id, {:rewind, to, _text}) do
    session = runtime.kernel.session
    call = session.calls[id]
    others = for {other, %{outcome: nil} = open} <- session.calls, other != id, do: {other, open}

    cond do
      call.stopping or Plugin.stopping?(session) -> {:error, :stopped}
      call.mode == :background -> {:error, :in_background}
      busy?(runtime, id, others) -> {:error, :busy}
      others != [] -> :wait
      not on_path?(runtime, to) -> {:error, {:no_such_position, to}}
      true -> :go
    end
  end

  # A later rewind that is here already fails on the next look, which nothing else
  # may bring about: a result that just came in is the only one that is written.
  defp look_again(runtime, id) do
    if Enum.any?(runtime.calls.open, fn {other, _open} ->
         other > id and wants?(runtime, other)
       end),
       do: Runtime.advance(runtime),
       else: runtime
  end

  # What doesn't end by itself before the Run goes on, a branch, and the first of
  # several rewinds goes before the others.
  defp busy?(runtime, id, others) do
    Enum.any?(others, fn {other, open} ->
      open.mode == :background or open.fork or (other < id and wants?(runtime, other))
    end)
  end

  @doc "Has the call fail that asked for a rewind which couldn't be done."
  @spec failed(Runtime.t(), Entry.call_id(), term()) :: Runtime.t()
  def failed(%Runtime{} = runtime, id, reason),
    # Nothing to do if the call, or the whole state, is gone meanwhile.
    do: if(wants?(runtime, id), do: fail(runtime, id, reason), else: runtime)

  @doc """
  Writes the group, once the plugins that come back are ready. See
  `Shifu.Kernel.Runtime.change/3`.

  A branch doesn't change the plugins, which are those of the main line, so its
  rewind is written without asking for any: `:kept`.
  """
  @spec write(Runtime.t(), Runtime.from(), Setup.t() | :kept) :: Runtime.t()
  def write(%Runtime{} = runtime, {{:call, id}, rewind} = from, :kept) do
    refused = &answer(&1, from, &2)
    ask(runtime, id, rewind, rewind.list, refused, fn _runtime -> true end)
  end

  def write(%Runtime{} = runtime, {{:call, id}, rewind} = from, %Setup{} = setup) do
    runtime = %{runtime | change: %{from: from, setup: setup, refused: nil}}

    # Not if the manager has started again meanwhile.
    ask(runtime, id, rewind, setup.data, &Runtime.refuse/2, fn runtime ->
      runtime.change != nil and runtime.kernel.session.configured == setup.base
    end)
  end

  # A branch has asked nobody, so there is no change to note this on.
  defp answer(runtime, from, reason) do
    :ok = Runtime.reply(runtime, from, {:error, reason})
    runtime
  end

  # Asks the plugins about the two entries, and writes what came of that if it still
  # holds then.
  defp ask(runtime, id, rewind, list, refused, holds?) do
    job = &group(&1, &2, id, rewind, list, runtime.new_input?)

    Rounds.run(runtime, @asked, job, fn
      {:stuck, reason, runtime} ->
        refused.(runtime, reason)

      {{:error, reason}, _draft, runtime} ->
        refused.(runtime, reason)

      {answer, draft, runtime} ->
        if holds?.(runtime),
          do: put(runtime, answer, draft),
          else: Runtime.advance(%{runtime | rewinding: nil})
    end)
  end

  defp put(runtime, {:group, entries}, _draft), do: Runtime.go_back(runtime, entries)

  # Nothing goes back: only what became of the call is written.
  defp put(runtime, :instead, draft),
    do: Runtime.write(%{runtime | rewinding: nil}, draft, &elem(&1, 1))

  defp look(runtime, id, {:rewind, to, text}, then) do
    Runtime.inputs(%{runtime | new_input?: false}, id, fn
      {:ok, _last, true}, runtime ->
        then.(fail(runtime, id, :new_input))

      {:ok, nil, _new?}, runtime when to == :last_input ->
        then.(fail(runtime, id, :no_input))

      {:ok, last, _new?}, runtime ->
        position = if to == :last_input, do: last, else: to
        look_at(runtime, id, position, text, then)

      {:error, reason}, runtime ->
        then.(fail(runtime, id, reason))
    end)
  end

  defp look_at(runtime, id, position, text, then) do
    Runtime.target(runtime, position, fn
      {:ok, target}, runtime ->
        branched = Entry.branched(target.from, nil, %{rewound_to: target.from})
        input_id = {:rewind, runtime.kernel.session.branch, id}
        input = Entry.input_received(input_id, text, %{rewound_to: target.from})
        rewind = Map.merge(target, %{entry: branched, proof: input, branch: self()})
        then.(%{runtime | asking: {{{:call, id}, rewind}, target.list}})

      {:error, reason}, runtime ->
        then.(fail(runtime, id, reason))
    end)
  end

  defp group(%State{session: session} = state, at, id, rewind, list, new_input?) do
    draft = Draft.new(state, at)
    outcome = Entry.call_finished(id, :ok, %{rewound_to: rewind.entry.data.from})

    with :ok <- ready(session, id, new_input?),
         {:ok, left} <- Gate.put(draft, outcome),
         # A plugin may deny the result.
         true <- Enum.any?(left.entries, &match?(%{data: %{call_id: ^id, outcome: :ok}}, &1)),
         {:ok, said} <- Gate.put(left, rewind.proof) do
      entries = assemble(state, left, said, rewind, list)
      {{:group, entries}, Draft.drop(said, state)}
    else
      false -> instead(draft, outcome)
      {:deny, reason} -> instead(draft, Entry.call_finished(id, :error, reason))
      {:crash, crash, crashed} -> {{:error, crash}, Draft.drop(crashed, state)}
      {:error, reason} -> {{:error, reason}, draft}
    end
  end

  defp instead(draft, outcome) do
    case Gate.put(draft, outcome) do
      {:ok, written} -> {:instead, written}
      {:crash, crash, crashed} -> {{:error, crash}, Draft.drop(crashed, draft.state)}
    end
  end

  # What plugins add to the text says which entry it stands beside, and that entry
  # moves back by what comes between.
  defp assemble(state, left, said, rewind, list) do
    before = Draft.entries(left)
    cancelled = for call <- rewind.calls, do: Entry.call_finished(call, :cancelled, :branched)
    configured = if rewind.list == list, do: [], else: [Entry.configured(list)]
    between = Enum.concat([[rewind.entry], cancelled, configured])

    moved = next_number(state, before ++ between) - next_number(state, before)
    text = said |> Draft.entries() |> Enum.drop(length(before)) |> Enum.map(&shift(&1, moved))

    Enum.concat([before, between, text])
  end

  # The number that the entry after these gets.
  defp next_number(%State{lines: lines, session: %{branch: branch}}, entries) do
    lines =
      entries
      |> Enum.with_index(lines.position + 1)
      |> Enum.reduce(lines, fn {entry, position}, lines ->
        lines |> Lines.add(%{entry | position: position, branch: branch}) |> elem(1)
      end)

    Lines.next_number(lines, branch)
  end

  defp shift(%{data: %{beside: beside}} = entry, by) when is_integer(beside),
    do: put_in(entry.data.beside, beside + by)

  defp shift(entry, _by), do: entry

  # Something may have happened while the manager asked the plugins.
  defp ready(%Session{calls: calls} = session, id, new_input?) do
    open = for {other, %{outcome: nil}} <- calls, do: other

    cond do
      Plugin.stopping?(session) or match?(%{stopping: true}, calls[id]) -> {:error, :stopped}
      new_input? -> {:error, :new_input}
      open == [id] -> :ok
      true -> {:error, :busy}
    end
  end

  # Only back along the path: what the line has left is not for the model. A branch
  # keeps what it was told, so it doesn't go back before that.
  defp on_path?(_runtime, :last_input), do: true

  defp on_path?(%{kernel: %{lines: lines, session: session}}, position) do
    tip = Lines.tip(lines, session.branch)
    told = Map.get(session.ids, {:input_received, {:shifu_fork, session.branch}}, 0)
    position >= told and Lines.last_on_path(lines, tip, position) == position
  end

  defp wants?(runtime, id),
    do: match?(%{^id => %{result: {_entry, {:rewind, _to, _text}}}}, runtime.calls.open)

  # Its result is written like any other, at its turn.
  defp fail(runtime, id, reason) do
    open = %{runtime.calls.open[id] | result: {Entry.call_finished(id, :error, reason), []}}
    Runtime.advance(%{runtime | calls: Calls.put(runtime.calls, open), rewinding: nil})
  end
end
