defmodule Shifu.Kernel.ModelRewind do
  @moduledoc """
  The rewind that a tool asks for by returning `{:rewind, to, text}`, see
  `t:Shifu.Tool.run/0`.

  The result of such a call waits until the other calls of the Run have ended.
  Then the line is looked at where it goes back to, and the plugins there are got
  ready, as for `Shifu.rewind/3`. One group is written: the
  outcome of the call and the end of the Run, on the part that is left, `:thread_rewound`,
  what is open at that point as cancelled, and the next Run with the text as its input.

  Unlike a stop, this is something plugins have a say in. They are asked about the
  outcome and the text, with the Session as it is before going back: it still
  knows what was read, so secrets are taken out of the text.

  If it can't be done, nothing goes back, and the call fails with the reason.

  No input is left behind that the model hasn't seen: those wait for the next Run.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Gate
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.Plugin
  alias Shifu.Session

  @main Lines.main()

  @typedoc "Where to go back to, and what to say there."
  @type wanted :: {:rewind, Entry.from() | :last_input, String.t()}

  @doc """
  Whether the rewind of a call that has ended with one can start now. It has to `:wait` for
  the other calls of the Run.
  """
  @spec due(Runtime.t(), OpenCall.t()) :: :go | :wait | {:error, term()}
  def due(%Runtime{rewinding: id}, %OpenCall{id: id}), do: :wait
  def due(%Runtime{} = runtime, %OpenCall{id: id} = open), do: may_go(runtime, id, wanted(open))

  @doc "What a call has ended with, if it is a rewind, `nil` otherwise."
  @spec wanted(OpenCall.t()) :: wanted() | nil
  def wanted(%OpenCall{result: {_entry, {:rewind, _to, _text} = wanted}}), do: wanted
  def wanted(%OpenCall{}), do: nil

  # Whether the rewind of a call can start now.
  defp may_go(runtime, id, {:rewind, to, _text}) do
    session = runtime.kernel.session
    call = session.calls[id]
    others = for {other, %{outcome: nil} = open} <- session.calls, other != id, do: {other, open}
    inside = Session.inside(session, id)

    cond do
      call.stopping or Plugin.stopping?(session) -> {:error, :stopped}
      call.mode == :background -> {:error, :in_background}
      busy?(runtime, id, call, Enum.reject(others, &(elem(&1, 0) in inside))) -> {:error, :busy}
      others != [] -> :wait
      not on_path?(runtime, to) -> {:error, {:no_such_position, to}}
      true -> :go
    end
  end

  @doc """
  What calls that wait for their rewind have asked for from inside and left. It has to be
  stopped, as nothing goes back before it has ended.
  """
  @spec left(Runtime.t()) :: [Entry.call_id()]
  def left(%Runtime{calls: %{open: open}, kernel: %{session: session}} = runtime) do
    for id <- Enum.sort(Map.keys(open)),
        wants?(runtime, id),
        inner <- Session.inside(session, id),
        not session.calls[inner].stopping,
        do: inner
  end

  # What doesn't end by itself before the Run goes on, a fork, and the first of
  # several rewinds goes before the others. Whoever asked for one from inside waits for it.
  defp busy?(_runtime, _id, %{source: {:call, _holder}}, _others), do: true

  defp busy?(%{kernel: %{lines: lines}, line: line} = runtime, id, _call, others) do
    Lines.running?(lines, line) or
      Enum.any?(others, fn {other, open} ->
        open.mode == :background or open.fork != false or (other < id and wants?(runtime, other))
      end)
  end

  @doc "Has the call fail that asked for a rewind which couldn't be done."
  @spec failed(Runtime.t(), Entry.call_id(), term()) :: Runtime.t()
  def failed(%Runtime{} = runtime, id, reason),
    # Nothing to do if the call, or the whole state, is gone meanwhile.
    do: if(wants?(runtime, id), do: fail(runtime, id, reason), else: runtime)

  @doc "Finds out what the line has where a call goes back to, for a job."
  @spec target(Shifu.Kernel.Job.context(), State.t(), wanted()) ::
          {:ok, map()} | {:error, term()}
  def target(_context, %State{last_input: nil}, {:rewind, :last_input, _text}),
    do: {:error, :no_input}

  def target(%{tape: tape, initial: initial}, %State{last_input: last}, {:rewind, to, _text}),
    do: Storage.target(tape, initial, if(to == :last_input, do: last, else: to))

  @doc "Goes on once it is known what the line has at the position it goes back to."
  @spec looked(Runtime.t(), Entry.call_id(), wanted(), map()) :: Runtime.t()
  def looked(%Runtime{} = runtime, id, {:rewind, _to, text}, target) do
    rewound = Entry.thread_rewound(target.from, nil)
    meta = %{rewound_to: target.from}
    input = Entry.input_received({:rewind, id}, text, source: "rewind", meta: meta)
    rewind = Map.merge(target, %{entry: rewound, proof: input})
    %{runtime | asking: {{{:call, id}, rewind}, target.list}}
  end

  @doc """
  Writes what came of `group/4`. For a refusal the change of the plugins is what is noted as
  refused, or whoever waits hears it: a fork has no such change.
  """
  @spec go_back(Runtime.t(), Runtime.from(), term(), Draft.t()) :: Runtime.t()
  def go_back(%Runtime{change: change} = runtime, from, answer, draft) do
    # Not if the plugins had to start over meanwhile.
    holds? = change == nil or runtime.kernel.session.configured == change.setup.base

    case answer do
      {kind, reason} when kind in [:error, :crash] ->
        if change == nil, do: :ok = Runtime.reply(from, {:error, reason})
        Runtime.refuse(runtime, reason)

      _written when not holds? ->
        Runtime.advance(%{runtime | rewinding: nil})

      {:group, entries} ->
        Runtime.go_back(runtime, entries)

      # Only what became of the call is written.
      :instead ->
        %{runtime | rewinding: nil} |> Runtime.write(draft) |> elem(1)
    end
  end

  @doc """
  Computes the group, once the plugins that come back are ready, for a job. A fork doesn't
  change the plugins, so for it `setup` is `:kept`.

  With `{:group, entries}` those are written in place of the draft: the line goes on from
  elsewhere. With `:instead` nothing goes back, and the draft has what became of the call.
  """
  @spec group(Draft.t(), Entry.call_id(), map(), Setup.t() | :kept) ::
          {{:group, [Entry.t(), ...]} | :instead | {:error | :crash, term()}, Draft.t()}
  def group(%Draft{state: %State{session: session}} = draft, id, rewind, setup) do
    list = if setup == :kept, do: rewind.list, else: setup.data
    outcome = Entry.call_finished(id, :ok, %{rewound_to: rewind.entry.data.from})

    with :ok <- ready(session, id),
         {:ok, left} <- Gate.put(draft, outcome),
         # A plugin may deny the result.
         true <- Enum.any?(left.entries, &match?(%{data: %{call_id: ^id, outcome: :ok}}, &1)),
         {:ok, left} <- Draft.put(left, Entry.run_finished(session.run.id, :completed)),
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
    next = [Entry.run_started(:model, false)]
    between = Enum.concat(Runtime.group(rewind, list, :rewound), next)

    said = said |> Draft.entries() |> Enum.drop(length(before))
    Enum.concat([before, between, Enum.map(said, &shift(&1, length(between)))])
  end

  defp shift(%{data: %{beside: {line, number}}} = entry, by),
    do: put_in(entry.data.beside, {line, number + by})

  defp shift(entry, _by), do: entry

  # Something may have happened while the plugins were asked.
  defp ready(%Session{calls: calls} = session, id) do
    open = for {other, %{outcome: nil}} <- calls, do: other

    cond do
      Plugin.stopping?(session) or match?(%{stopping: true}, calls[id]) -> {:error, :stopped}
      open == [id] -> :ok
      true -> {:error, :busy}
    end
  end

  # Only back along the path: what the line has left is not for the model.
  defp on_path?(_runtime, :last_input), do: true

  defp on_path?(%{kernel: %{lines: lines, session: session} = kernel}, to),
    do: Lines.on_path?(lines, Lines.tip(lines, session.line), to) and not before_told?(kernel, to)

  @doc """
  Whether a position is from before a fork was told what it is for, or from before it was
  opened if it was stopped before that. The main line has none.
  """
  @spec before_told?(State.t(), Entry.from()) :: boolean()
  def before_told?(%State{session: %{line: @main}}, _to), do: false

  def before_told?(%State{session: %{line: line} = session, lines: lines}, to) do
    told = session.ids[{:input_received, {:shifu_fork, Lines.opening(line)}}]
    first = told || {line, 1}
    Lines.on_path?(lines, first, to) and first != to
  end

  defp wants?(%{calls: %{open: open}}, id),
    do: is_map_key(open, id) and wanted(open[id]) != nil

  @doc "Has the call fail, whose result is written like any other then, at its turn."
  @spec fail(Runtime.t(), Entry.call_id(), term()) :: Runtime.t()
  def fail(%Runtime{} = runtime, id, reason) do
    open = %{runtime.calls.open[id] | result: {Entry.call_finished(id, :error, reason), []}}
    Runtime.advance(%{runtime | calls: Calls.put(runtime.calls, open), rewinding: nil})
  end
end
