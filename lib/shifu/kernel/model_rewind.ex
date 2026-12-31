defmodule Shifu.Kernel.ModelRewind do
  @moduledoc """
  The rewind that a tool asks for by returning `{:rewind, to, text}`, see
  `t:Shifu.Tool.run/0`.

  The result of such a call waits until the other calls of the Run have ended.
  Then the line is looked at where it goes back to, and the plugins there are got
  ready, as for `Shifu.rewind/3`. One group is written: the
  outcome of the call, on the part that is left, `:thread_rewound`, the calls open at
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
  alias Shifu.Kernel.Groups
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.Plugin
  alias Shifu.Session

  # Who has a say in the two entries.
  @asked [:prepare_entry, :revise_entry, :check_entry, :apply_entry]

  @typedoc "Where to go back to, and what to say there."
  @type wanted :: {:rewind, Entry.from() | :last_input, String.t()}

  @doc "Whether an input is the text a rewind has left."
  @spec input?(term()) :: boolean()
  def input?({:rewind, _call_id}), do: true
  def input?(_input_id), do: false

  @doc "Whether an entry is an input that no rewind has left."
  @spec from_outside?(Entry.t()) :: boolean()
  def from_outside?(%Entry{type: :input_received, data: %{input_id: id}}), do: not input?(id)
  def from_outside?(%Entry{}), do: false

  @doc """
  Takes the result of a call that wants to go back, and `then` what comes after it, unless
  the Tape is read for it: then that follows once it is known what the line has there.
  """
  @spec due(Runtime.t(), OpenCall.t(), (Runtime.t() -> Runtime.t())) :: Runtime.t()
  def due(%Runtime{rewinding: id} = runtime, %OpenCall{id: id}, then), do: then.(runtime)

  def due(%Runtime{} = runtime, %OpenCall{id: id, result: {_entry, wanted}}, then) do
    case may_go(runtime, id, wanted) do
      :go -> look(%{runtime | rewinding: id}, id, wanted)
      :wait -> then.(look_again(runtime, id))
      {:error, reason} -> then.(fail(runtime, id, reason))
    end
  end

  # Whether the rewind of a call can start now.
  defp may_go(runtime, id, {:rewind, to, _text}) do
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

  # What doesn't end by itself before the Run goes on, a fork, and the first of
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

  A fork doesn't change the plugins, which are those of the main line, so its
  rewind is written without asking for any: `:kept`.
  """
  @spec write(Runtime.t(), Runtime.from(), Setup.t() | :kept) :: Runtime.t()
  def write(%Runtime{} = runtime, {{:call, id}, rewind} = from, :kept) do
    refused = &answer(&1, from, &2)
    ask(runtime, id, rewind, rewind.list, refused, fn _runtime -> true end)
  end

  def write(%Runtime{} = runtime, {{:call, id}, rewind} = from, %Setup{} = setup) do
    runtime = %{runtime | change: %{from: from, setup: setup, refused: nil}}

    # Not if the plugins had to start over meanwhile.
    ask(runtime, id, rewind, setup.data, &Runtime.refuse/2, fn runtime ->
      runtime.change != nil and runtime.kernel.session.configured == setup.base
    end)
  end

  # A fork has asked nobody, so there is no change to note this on.
  defp answer(runtime, from, reason) do
    :ok = Runtime.reply(runtime, from, {:error, reason})
    runtime
  end

  # Asks the plugins about the two entries, and writes what came of that if it still
  # holds then.
  defp ask(runtime, id, rewind, list, refused, holds?) do
    job = &group(&1, id, rewind, list, runtime.new_input?)

    Groups.run(runtime, @asked, job, fn
      {{kind, reason}, _draft, runtime} when kind in [:error, :crash] ->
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
    do: %{runtime | rewinding: nil} |> Runtime.write(draft) |> elem(1)

  defp look(%{tape: tape, initial: initial} = runtime, id, {:rewind, to, _text} = wanted) do
    Runtime.read(%{runtime | new_input?: false}, {:model_rewind, id, wanted}, fn ->
      with {:ok, last, new?} <- Storage.inputs(tape, id),
           {:ok, position} <- position(to, last, new?),
           do: Storage.target(tape, initial, position)
    end)
  end

  defp position(_to, _last, true), do: {:error, :new_input}
  defp position(:last_input, nil, false), do: {:error, :no_input}
  defp position(:last_input, last, false), do: {:ok, last}
  defp position(to, _last, false), do: {:ok, to}

  @doc "Goes on once it is known what the line has at the position it goes back to."
  @spec looked(Runtime.t(), Entry.call_id(), wanted(), {:ok, map()} | {:error, term()}) ::
          Runtime.t()
  def looked(%Runtime{} = runtime, id, {:rewind, _to, text}, {:ok, target}) do
    rewound = Entry.thread_rewound(target.from, nil)
    input = Entry.input_received({:rewind, id}, text, %{rewound_to: target.from})
    rewind = Map.merge(target, %{entry: rewound, proof: input})
    %{runtime | asking: {{{:call, id}, rewind}, target.list}}
  end

  def looked(%Runtime{} = runtime, id, _wanted, {:error, reason}), do: fail(runtime, id, reason)

  defp group(
         %Draft{state: %State{session: session}} = draft,
         id,
         rewind,
         list,
         new_input?
       ) do
    outcome = Entry.call_finished(id, :ok, %{rewound_to: rewind.entry.data.from})

    with :ok <- ready(session, id, new_input?),
         {:ok, left} <- Gate.put(draft, outcome),
         # A plugin may deny the result.
         true <- Enum.any?(left.entries, &match?(%{data: %{call_id: ^id, outcome: :ok}}, &1)),
         {:ok, said} <- Gate.put(left, rewind.proof) do
      {{:group, assemble(left, said, rewind, list)}, draft}
    else
      false -> instead(draft, outcome)
      {:deny, reason} -> instead(draft, Entry.call_finished(id, :error, reason))
      {:crash, crash} -> {{:crash, crash}, draft}
      {:error, reason} -> {{:error, reason}, draft}
    end
  end

  defp instead(draft, outcome) do
    case Gate.put(draft, outcome) do
      {:ok, written} -> {:instead, written}
      {:crash, crash} -> {{:crash, crash}, draft}
    end
  end

  # What plugins add to the text says which entry it stands beside, and that entry
  # moves back by what comes between.
  defp assemble(left, said, rewind, list) do
    before = Draft.entries(left)
    cancelled = for call <- rewind.calls, do: Entry.call_finished(call, :cancelled, :rewound)
    changed = if rewind.list == list, do: [], else: [Entry.plugins_changed(list)]
    between = Enum.concat([[rewind.entry], cancelled, changed])

    said = said |> Draft.entries() |> Enum.drop(length(before))
    Enum.concat([before, between, Enum.map(said, &shift(&1, length(between)))])
  end

  defp shift(%{data: %{beside: {line, number}}} = entry, by),
    do: put_in(entry.data.beside, {line, number + by})

  defp shift(entry, _by), do: entry

  # Something may have happened while the plugins were asked.
  defp ready(%Session{calls: calls} = session, id, new_input?) do
    open = for {other, %{outcome: nil}} <- calls, do: other

    cond do
      Plugin.stopping?(session) or match?(%{stopping: true}, calls[id]) -> {:error, :stopped}
      new_input? -> {:error, :new_input}
      open == [id] -> :ok
      true -> {:error, :busy}
    end
  end

  # Only back along the path: what the line has left is not for the model. A fork
  # keeps what it was told, so it doesn't go back before that.
  defp on_path?(_runtime, :last_input), do: true

  defp on_path?(%{kernel: %{lines: lines, session: session}}, to) do
    told = session.ids[{:input_received, {:shifu_fork, session.line}}]

    Lines.on_path?(lines, Lines.tip(lines, session.line), to) and
      (told == nil or not Session.later?(session, told, to))
  end

  defp wants?(runtime, id),
    do: match?(%{^id => %{result: {_entry, {:rewind, _to, _text}}}}, runtime.calls.open)

  # Its result is written like any other, at its turn.
  defp fail(runtime, id, reason) do
    open = %{runtime.calls.open[id] | result: {Entry.call_finished(id, :error, reason), []}}
    Runtime.advance(%{runtime | calls: Calls.put(runtime.calls, open), rewinding: nil})
  end
end
