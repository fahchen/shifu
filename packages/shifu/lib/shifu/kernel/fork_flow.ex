defmodule Shifu.Kernel.ForkFlow do
  @moduledoc """
  What a line does about the forks it has opened.

  The rules it follows:

    * A fork that has something to do has processes, and so has each line above it. An idle
      one is started once somebody wants something of it, or a fork of its own has reported.
    * A call that gives a fork something to do ends with what the fork reports next, once what
      it was given is on its line. Of a report that no call waits for, this line gets a copy.
      Both are read from the Tape, so they don't get lost, and none is taken twice.
    * A fork that is at work for a call which has ended stops that.
    * A fork is closed if its call isn't on the path of this line any more, if this line has
      taken over what it has, or what one below it has, if it kept breaking, if nobody wants it,
      and if this line is about to be closed. It writes that itself, after all forks below it
      have. If it has no process, this line does that for it and for those below it: then nobody
      else can.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Execution
  alias Shifu.Kernel.LineForks
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Storage
  alias Shifu.Session.Call

  @doc "The fork that a call is about."
  @spec line(Entry.call_id(), Call.t() | map()) :: Entry.line()
  def line(id, %{fork: true}), do: Lines.child(id)
  def line(_id, %{args: %{"line" => line}}), do: line

  @doc "Does what is due, while the state is what the Tape has."
  @spec see_to(Runtime.t()) :: Runtime.t()
  def see_to(%Runtime{} = runtime) do
    steps = [&take_reports/1, &close/1, &finish_closed/1, &stop_left/1, &start/1]
    # One that was just closed from here is still running in this state.
    Enum.reduce(steps, runtime, &if(Runtime.recorded?(&2), do: &1.(&2), else: &2))
  end

  # What forks have concluded with

  defp take_reports(runtime) do
    Enum.reduce(Lines.reports(runtime.kernel.lines, runtime.line), runtime, fn
      %{calls: []} = report, runtime -> Runtime.if_current(runtime, &copy(&1, report))
      %{calls: calls} = report, runtime -> Enum.reduce(calls, runtime, &finish(&2, &1, report))
    end)
  end

  defp copy(runtime, %{fork: fork, number: number, outcome: {outcome, value, meta}}) do
    copy = Entry.fork_reported(fork, outcome, value, at: {fork, number}, meta: meta)
    runtime |> Runtime.force([copy]) |> elem(1)
  end

  defp finish(runtime, id, %{outcome: outcome}) do
    case runtime.calls.open do
      %{^id => %{status: status}} when status in [:requested, :running] ->
        finished(runtime, id, outcome)

      _ended ->
        runtime
    end
  end

  defp finished(runtime, id, {outcome, value, meta}) do
    fork = line(id, runtime.kernel.session.calls[id])
    meta = Map.put(meta, :fork, fork)

    # What opens it may still be written, by a storage that has given up on it.
    if Lines.opening(fork) == id and Lines.how(runtime.kernel.lines, fork) == :requested do
      case on_tape(runtime, fork) do
        {:ok, true} -> write_finished(runtime, id, outcome, value, meta)
        {:ok, false} -> write_finished(runtime, id, outcome, value, Map.put(meta, :opened, false))
        {:error, reason} -> Runtime.cant_read(runtime, reason)
      end
    else
      write_finished(runtime, id, outcome, value, meta)
    end
  end

  defp write_finished(runtime, id, outcome, value, meta) do
    entry = Entry.call_finished(id, outcome, value, meta)
    calls = Calls.finished(runtime.calls, runtime.calls.open[id], {entry, []})
    Runtime.advance(%{runtime | calls: calls})
  end

  defp on_tape(%{tape: tape}, fork) do
    case Storage.after_last(tape, fork, %{}) do
      {:ok, []} -> {:ok, false}
      {:ok, _entries} -> {:ok, true}
      {:error, reason} -> {:error, reason}
    end
  end

  # Forks that can't go on

  defp close(%{kernel: %{lines: lines}, line: line} = runtime) do
    path = Lines.path(lines, Lines.tip(lines, line))
    wanted = wanted(runtime)

    Enum.reduce(Lines.open_forks(lines, line), runtime, fn fork, runtime ->
      case reason(runtime, fork, path, wanted) do
        nil -> runtime
        reason -> Runtime.if_current(runtime, &close(&1, fork, reason))
      end
    end)
  end

  defp wanted(runtime) do
    calls =
      for {_id, %{status: :running, line: fork} = open} <- runtime.calls.open,
          fork != nil,
          call(runtime, open).fork == :close,
          do: fork

    Map.keys(runtime.forks.closing) ++ calls
  end

  defp reason(%{forks: %{failed: failed, ending: ending}}, fork, path, wanted) do
    cond do
      is_map_key(failed, fork) -> {:failed, failed[fork]}
      not Lines.in_path?(path, Lines.opening(fork)) -> :rewound
      Enum.any?(path, &taken_over?(&1, fork)) -> :rewound
      fork in wanted -> :closed
      true -> ending
    end
  end

  # This line goes on from what the fork has, or one below it.
  defp taken_over?({line, _first, _last}, fork), do: line == fork or Lines.below?(line, fork)

  # It has nothing on the Tape that could be closed, so it is over with its call.
  defp close(%{kernel: %{lines: %{last: last}}} = runtime, fork, reason)
       when not is_map_key(last, fork) do
    case on_tape(runtime, fork) do
      {:ok, true} -> %{runtime | outdated?: true}
      {:ok, false} -> close_unopened(runtime, fork, reason)
      {:error, reason} -> Runtime.cant_read(runtime, reason)
    end
  end

  defp close(runtime, fork, reason) do
    cond do
      not is_map_key(runtime.forks.up, fork) -> close_for_it(runtime, fork, reason)
      is_tuple(reason) -> %{runtime | forks: LineForks.stop(runtime.forks, fork)}
      true -> %{runtime | forks: LineForks.close(runtime.forks, fork, reason)}
    end
  end

  defp close_unopened(runtime, fork, reason) do
    opening = Lines.opening(fork)

    case {reason, runtime.calls.open} do
      {{:failed, reason}, %{^opening => %{status: status}}} when status != :finished ->
        finished(runtime, opening, {:error, reason, %{}})

      {:closed, _calls} when is_map_key(runtime.forks.up, fork) ->
        Runtime.stop_call(runtime, opening)

      {:closed, %{^opening => %{status: status}}} when status != :finished ->
        finished(runtime, opening, {:cancelled, nil, %{}})

      _over_soon ->
        runtime
    end
  end

  # Those below it have no process either. One is written in each turn, so that this line still
  # answers in between.
  defp close_for_it(%{kernel: %{lines: lines}} = runtime, fork, reason) do
    case Lines.open_below(lines, fork) do
      [lowest | _others] ->
        entry = Entry.fork_closed(below(reason), Lines.waiting(lines, lowest))
        Runtime.close_fork(runtime, lowest, entry)

      [] ->
        waiting = for %{id: id} <- waiting(runtime, fork), do: id
        Runtime.close_fork(runtime, fork, Entry.fork_closed(reason, Enum.sort(waiting)))
    end
  end

  # They didn't break, nobody is left to want them.
  defp below({:failed, _reason}), do: :closed
  defp below(reason), do: reason

  # The calls that wait for what a fork reports.
  defp waiting(runtime, fork) do
    for {_id, %{line: ^fork, status: status} = open} <- runtime.calls.open,
        status in [:requested, :running],
        call(runtime, open).fork != :close,
        do: open
  end

  # Whoever waits for that, and what is left of its processes.
  defp finish_closed(%{kernel: %{lines: lines}, forks: forks} = runtime) do
    closed? = &(Lines.how(lines, &1) == :closed)
    {done, closing} = Enum.split_with(forks.closing, fn {fork, _froms} -> closed?.(fork) end)
    for {_fork, froms} <- done, from <- froms, do: Runtime.reply(from, :ok)

    forks = %{
      forks
      | closing: Map.new(closing),
        failed: Map.reject(forks.failed, &closed?.(elem(&1, 0)))
    }

    forks =
      forks
      |> LineForks.lines()
      |> Enum.filter(closed?)
      |> Enum.reduce(forks, &LineForks.stop(&2, &1))

    over =
      for {_id, %{status: :running, line: fork} = open} <- runtime.calls.open,
          fork != nil,
          closed?.(fork),
          do: open

    Enum.reduce(over, %{runtime | forks: forks}, fn open, runtime ->
      case call(runtime, open) do
        %{fork: :close} -> finished(runtime, open.id, {:ok, nil, %{}})
        _waits_in_vain -> finished(runtime, open.id, {:error, :fork_closed, %{}})
      end
    end)
  end

  # What a fork does for nobody

  defp stop_left(%{kernel: %{lines: lines, session: session}, forks: forks} = runtime) do
    {running, rest} =
      forks |> LineForks.lines() |> Enum.split_with(&(Lines.how(lines, &1) == :running))

    forks =
      for fork <- running,
          id <- Lines.asked(lines, fork),
          not open?(session, id),
          reduce: Enum.reduce(rest, forks, &LineForks.stopped(&2, &1)),
          do: (forks -> LineForks.stop_work(forks, fork, id))

    %{runtime | forks: forks}
  end

  defp open?(session, id), do: match?(%{^id => %{outcome: nil}}, session.calls)

  # Processes

  defp start(%{kernel: %{lines: lines}, line: line} = runtime) do
    for fork <- Lines.open_forks(lines, line),
        not is_map_key(runtime.forks.up, fork),
        Lines.how(lines, fork) == :running or Lines.running?(lines, fork) or
          Lines.untaken?(lines, fork) or waiting(runtime, fork) != [],
        reduce: runtime do
      runtime -> start_processes(runtime, fork)
    end
  end

  defp start_processes(runtime, fork, first \\ []) do
    case LineForks.start(runtime.forks, fork, args(runtime, fork), first) do
      {:ok, forks} ->
        %{runtime | forks: forks}

      {:error, :unavailable, forks} ->
        Runtime.try_again(%{runtime | forks: forks})

      {:error, {:failed, reason}, forks} ->
        {:error, text, []} = Execution.crashed(reason)
        Runtime.advance(%{runtime | forks: LineForks.failed(forks, fork, text)})
    end
  end

  # Once it is opened it has all of this on the Tape, but for what it is told.
  defp args(%{kernel: %{session: session}}, fork) do
    case session.calls[Lines.opening(fork)] do
      %{outcome: nil, args: args} -> LineForks.args(args)
      _ended -> nil
    end
  end

  @doc "Starts a call that is about a fork."
  @spec start(Runtime.t(), OpenCall.t(), Call.t()) :: Runtime.t()
  def start(%Runtime{} = runtime, %OpenCall{id: id} = open, %{fork: kind} = call) do
    fork = line(id, call)

    runtime = %{
      runtime
      | calls: Calls.put(runtime.calls, %{open | status: :running, request: nil, line: fork})
    }

    case {Lines.how(runtime.kernel.lines, fork), kind} do
      {:closed, _kind} ->
        Runtime.advance(runtime)

      {_open, :close} ->
        Runtime.advance(runtime)

      {_open, _work} ->
        :ok = tell(runtime, runtime.calls.open[id])
        Runtime.advance(runtime)
    end
  end

  # One that is opened has that from its call.
  defp tell(runtime, %{id: id, line: fork} = open) do
    case call(runtime, open) do
      %{fork: :continue, args: %{"task" => task}} -> LineForks.work(runtime.forks, fork, id, task)
      _opened_or_closed -> :ok
    end
  end

  # What a fork says

  @doc "Tells a fork that has read the Tape what it is to do, and what it is to stop."
  @spec ready(Runtime.t(), Entry.line()) :: Runtime.t()
  def ready(%Runtime{} = runtime, fork) do
    runtime = %{runtime | forks: LineForks.ready(runtime.forks, fork)}

    mine =
      for {_id, %{status: :running, line: ^fork} = open} <- Enum.sort(runtime.calls.open),
          do: open

    runtime =
      Enum.reduce(mine, runtime, fn
        %{stop?: true, id: id}, runtime ->
          %{runtime | forks: LineForks.stop_work(runtime.forks, fork, id)}

        open, runtime ->
          :ok = tell(runtime, open)
          runtime
      end)

    Runtime.advance(runtime)
  end

  @doc "Ends a call whose text a fork doesn't have on its line, and never will."
  @spec refused(Runtime.t(), Entry.call_id(), {Entry.outcome(), term()}) :: Runtime.t()
  def refused(%Runtime{} = runtime, id, {outcome, value}) do
    case runtime.calls.open do
      %{^id => %{status: :running}} -> finished(runtime, id, {outcome, value, %{}})
      _ended -> runtime
    end
  end

  @doc """
  Takes note that a fork can't go on, which has said so itself. If only its plugins can't be had
  and it has nothing open, the calls that wait for it fail, and the next one may find them.
  """
  @spec failed(Runtime.t(), Entry.line(), term()) :: Runtime.t()
  def failed(%Runtime{} = runtime, fork, reason) do
    if reason != :background_run_crashed and idle?(runtime, fork),
      do: rest(runtime, fork, reason),
      else: Runtime.advance(%{runtime | forks: LineForks.failed(runtime.forks, fork, reason)})
  end

  # With one below it at work it would be started again right away.
  defp idle?(%{kernel: %{lines: lines}}, fork) do
    Lines.how(lines, fork) == :idle and
      not (Lines.running?(lines, fork) or Lines.untaken?(lines, fork))
  end

  defp rest(runtime, fork, reason) do
    runtime =
      Enum.reduce(waiting(runtime, fork), runtime, &finished(&2, &1.id, {:error, reason, %{}}))

    %{runtime | forks: LineForks.stop(runtime.forks, fork)}
  end

  @doc "Handles that the processes of a fork are gone."
  @spec gone(Runtime.t(), pid(), term()) :: Runtime.t()
  def gone(%Runtime{} = runtime, pid, reason) do
    fork = LineForks.find(runtime.forks, pid)
    runtime = look_below(runtime, fork)

    case LineForks.gone(runtime.forks, fork) do
      {:ended, forks} ->
        Runtime.advance(%{runtime | forks: forks})

      {:broke, forks} ->
        {:error, text, []} = Execution.crashed(reason)
        Runtime.advance(%{runtime | forks: LineForks.failed(forks, fork, text)})
    end
  end

  # What those below it wrote last may not have come through before it ended.
  defp look_below(%{kernel: %{lines: lines}} = runtime, fork) do
    if Lines.open_forks(lines, fork) == [], do: runtime, else: %{runtime | outdated?: true}
  end

  @doc "Ends a fork that hasn't done in time what it was asked to."
  @spec timeout(Runtime.t(), Entry.line(), Entry.call_id() | :all | :close) :: Runtime.t()
  def timeout(%Runtime{} = runtime, fork, :close) do
    if runtime.kernel == nil or Lines.how(runtime.kernel.lines, fork) == :closed,
      do: runtime,
      else: %{runtime | forks: LineForks.stop(runtime.forks, fork)}
  end

  def timeout(%Runtime{} = runtime, fork, id) do
    case runtime.calls.open do
      %{^id => %{status: :running, stop?: true}} ->
        runtime = %{runtime | forks: LineForks.stop(runtime.forks, fork)}
        finished(runtime, id, {:cancelled, nil, %{}})

      _in_time ->
        runtime
    end
  end

  @doc "Has all forks of this line closed, because it is to be closed itself after that."
  @spec close_all(Runtime.t(), :closed | :rewound) :: Runtime.t()
  def close_all(%Runtime{forks: %{ending: nil}} = runtime, reason),
    do: Runtime.advance(put_in(runtime.forks.ending, reason))

  def close_all(%Runtime{} = runtime, _reason), do: runtime

  # What others want of a fork

  @doc "Has a fork closed. Whoever asked hears once that is written."
  @spec close_fork(Runtime.t(), Entry.line(), GenServer.from()) :: Runtime.t()
  def close_fork(%Runtime{} = runtime, fork, from) do
    case unknown(runtime) || Lines.how(runtime.kernel.lines, fork) do
      {:error, _reason} = error ->
        reply(runtime, from, error)

      nil ->
        reply(runtime, from, {:error, {:no_such_line, fork}})

      :closed ->
        reply(runtime, from, :ok)

      _open ->
        closing = Map.update(runtime.forks.closing, fork, [from], &[from | &1])
        Runtime.advance(put_in(runtime.forks.closing, closing))
    end
  end

  @doc """
  Handles a request for a line below this one that had no process when it was sent. An idle
  fork is started for it, which takes it before anything else. Only its status needs none.
  """
  @spec pass_on(Runtime.t(), Entry.line(), term(), GenServer.from()) :: Runtime.t()
  def pass_on(%Runtime{} = runtime, line, request, from) do
    case unknown(runtime) || Lines.how(runtime.kernel.lines, line) do
      {:error, _reason} = error -> reply(runtime, from, error)
      nil -> reply(runtime, from, {:error, {:no_such_line, line}})
      :closed -> reply(runtime, from, closed(runtime, line, request))
      :idle when request == :status -> reply(runtime, from, %{state: :idle})
      :idle -> hand_on(runtime, line, request, from)
      _about_to_start -> reply(runtime, from, {:error, :restarting})
    end
  end

  defp hand_on(runtime, line, request, from) do
    next = Lines.toward(runtime.line, line)
    request = if next == line, do: request, else: {:on, line, request}
    thread = {:thread, Names.line(Runtime.session_id(runtime), next)}

    case Names.whereis(thread) do
      nil when is_map_key(runtime.forks.up, next) ->
        reply(runtime, from, {:error, :restarting})

      nil ->
        runtime = start_processes(runtime, next, [{request, from}])
        answer_for(runtime, Names.whereis(thread), from)

      pid ->
        send(pid, {:"$gen_call", from, request})
        answer_for(runtime, pid, from)
    end
  end

  # Nobody else would say so if it breaks before it has answered.
  defp answer_for(runtime, nil, from), do: reply(runtime, from, {:error, :restarting})

  defp answer_for(runtime, pid, from),
    do: %{runtime | passed_on: Map.put(runtime.passed_on, Process.monitor(pid), from)}

  @doc "What is asked of a fork that is closed. What was written before is there."
  @spec closed(Runtime.t(), Entry.line(), term()) :: :ok | {:rejected, :fork_closed}
  def closed(%Runtime{kernel: %{lines: lines}}, line, {op, entry}) when op in [:take, :push],
    do: if(Lines.sent?(lines, line, entry), do: :ok, else: {:rejected, :fork_closed})

  def closed(%Runtime{}, _line, {:close_fork, _fork}), do: :ok
  def closed(%Runtime{}, _line, _request), do: {:rejected, :fork_closed}

  defp unknown(%{kernel: nil, down: nil}), do: {:error, :starting}
  defp unknown(%{kernel: nil}), do: {:error, :storage_down}
  defp unknown(_runtime), do: nil

  defp reply(runtime, from, reply) do
    :ok = Runtime.reply(from, reply)
    runtime
  end

  defp call(runtime, %{id: id}), do: Map.fetch!(runtime.kernel.session.calls, id)
end
