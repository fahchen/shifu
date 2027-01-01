defmodule Shifu.Invariants do
  @moduledoc """
  What has to hold for every Tape, whatever happened.

  It only looks at the entries, never at the state of a plugin, so it doesn't
  repeat a mistake a plugin makes. `check/2` returns what is wrong, one text for
  each problem.
  """

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.Approval
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.BackgroundTests
  alias Shifu.Examples.Backup
  alias Shifu.Examples.Budget
  alias Shifu.Examples.Compaction
  alias Shifu.Examples.Guard
  alias Shifu.Examples.Redactor
  alias Shifu.Examples.SlackBridge
  alias Shifu.Plugin
  alias Shifu.Session

  @tools ["edit_file", "deploy", "run_tests", "backup", "slack_post"]
  @max_repeats 3
  @max_tries 3
  @max_requests 2

  @doc """
  Checks a Session that has come to rest.

  Takes what `Shifu.World.play/2` returns, and the plugins the Session had. A
  `Shifu.Examples.Budget` must have allowed two requests.
  """
  @spec check(%{entries: [Entry.t()], status: map(), runs: map()}, [module()]) :: [String.t()]
  def check(%{entries: entries, status: status, runs: runs}, plugins) do
    [runs, status] = numbers([runs, status])

    lost =
      for entry <- lost(entries), do: entry |> numbered() |> Map.update!(:position, &(&1 - 0.5))

    tape = entries |> Enum.map(&numbered/1) |> read(lost)

    rules =
      [
        &kernel/1,
        &run_entries/1,
        &assigns(&1, status, runs),
        &loop/1,
        &rest(&1, status),
        &runs_of_calls(&1, runs),
        &truth(&1, runs)
      ] ++
        for {plugin, rule} <- [
              {AutoLint, &lint/1},
              {Approval, &approval/1},
              {BackgroundTests, &tests/1},
              {Backup, &backup/1},
              {Budget, &budget/1},
              {Compaction, &summaries/1},
              {Guard, &secrets/1},
              {Redactor, &redacted/1},
              {SlackBridge, &posts/1}
            ],
            plugin in plugins,
            do: rule

    for rule <- rules, {false, position, problem} <- rule.(tape), do: "#{problem} (#{position})"
  end

  @doc """
  What has to hold for forks, on a Tape with any number of lines: a fork is closed at most once,
  nothing comes after that on its line, and each report is for calls that no other one is for.
  """
  @spec forks([Entry.t()]) :: [String.t()]
  def forks(entries) do
    for {line, own} <- Enum.group_by(entries, & &1.line), line != "main", reduce: [] do
      problems ->
        {_before, closed} = Enum.split_while(own, &(&1.type != :fork_closed))
        # A copy of what a fork below it has reported is for no call.
        calls = for %{type: type, data: %{calls: calls}} <- own, closing?(type), do: calls
        calls = Enum.concat(calls)

        problems ++
          if(length(closed) > 1,
            do: ["something comes after the fork #{line} was closed"],
            else: []
          ) ++
          if(calls != Enum.uniq(calls), do: ["the fork #{line} answers a call twice"], else: [])
    end
  end

  defp closing?(type), do: type in [:fork_reported, :fork_closed]

  # How calls have ended that nobody wrote the end of.
  defp lost(entries) do
    session = %{Session.new("") | number: List.first(entries).number - 1}

    {lost, _session} =
      Enum.flat_map_reduce(entries, session, fn entry, session ->
        session = Session.record(session, entry)
        {Plugin.lost_calls(entry, session), session}
      end)

    lost
  end

  # All of it is on the main line, so a number is enough to say where something is, and
  # the rules can compare those.
  defp numbered(%Entry{line: "main", number: number} = entry),
    do: entry |> Map.from_struct() |> numbers() |> Map.put(:position, number)

  defp numbers({"main", number}) when is_integer(number), do: number

  defp numbers(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> numbers() |> List.to_tuple()

  defp numbers([first | rest]), do: [numbers(first) | numbers(rest)]
  defp numbers(%struct{} = value), do: struct(struct, value |> Map.from_struct() |> numbers())
  defp numbers(map) when is_map(map), do: Map.new(map, &numbers/1)
  defp numbers(other), do: other

  # The rules are about plugins that are there once, whatever they are called.
  defp without_alias({plugin, as}) when is_atom(plugin) and is_atom(as), do: plugin
  defp without_alias(source), do: source

  # Every call with the positions of what happened to it. What is lost has ended right before
  # what says that a Run goes on or is over.
  defp read(entries, lost) do
    all = Enum.sort_by(entries ++ lost, & &1.position)

    calls =
      for %{type: :call_requested, position: id, data: data} <- entries do
        ends = for %{type: :call_finished, data: %{call_id: ^id}} = entry <- all, do: entry

        moves =
          for %{type: type, data: %{call_id: ^id}} = entry <- entries,
              type in [:call_deferred, :call_awaited],
              do: entry

        stops = for %{type: :stop_requested, data: %{target: ^id}} = entry <- entries, do: entry
        ended = List.first(ends)

        %{
          id: id,
          name: data.tool,
          source: without_alias(data.source),
          args: data.args,
          background: data.background,
          meta: data.meta,
          # Not in the conversation.
          hidden: data.meta[:message] == false,
          ends: length(ends),
          moves: moves,
          # `nil` sorts after every number, so what never happened is last.
          end: ended && ended.position,
          moved: position(Enum.filter(moves, &(&1.type == :call_deferred))),
          stopped: position(stops),
          outcome: ended && ended.data.outcome,
          value: ended && ended.data.value,
          # How it ended, whether anybody may see the result or not.
          was: was(ended)
        }
      end

    calls = Enum.map(calls, &Map.put(&1, :denied, &1.outcome == :denied))
    %{entries: entries, all: all, calls: calls, runs: runs(entries)}
  end

  # What the application has started is told to the application.
  defp wakes?(call, position) do
    meta =
      call.moves
      |> Enum.take_while(&(&1.position <= position))
      |> Enum.reduce(call.meta, &Map.merge(&2, &1.data.meta))

    if match?({:app, _id}, call.source), do: meta[:wake] == true, else: meta[:wake] != false
  end

  defp background?(call, position) do
    move = call.moves |> Enum.take_while(&(&1.position <= position)) |> List.last()
    match?(%{type: :call_deferred}, move)
  end

  defp alternating?(moves) do
    moves
    |> Enum.with_index()
    |> Enum.all?(fn {move, index} ->
      expected = if rem(index, 2) == 0, do: :call_deferred, else: :call_awaited
      move.type == expected
    end)
  end

  defp was(nil), do: nil
  defp was(%{data: %{outcome: :result_denied, value: %{was: was}}}), do: was
  defp was(%{data: %{outcome: outcome}}), do: outcome

  defp position([]), do: nil
  defp position([entry | _rest]), do: entry.position

  # Each Run, with the first stop in it, `nil` for what never happened. One that starts
  # in another one, or ends without being open, is a problem of the kernel.
  defp runs(entries) do
    entries
    |> Enum.reduce([], fn
      %{type: :run_started, position: at, data: data}, runs ->
        [%{id: at, kind: data.kind, stop: nil, end: nil, status: nil} | runs]

      %{type: :stop_requested, position: at, data: %{target: :run}}, [%{end: nil} = run | runs] ->
        [%{run | stop: run.stop || at} | runs]

      %{type: :run_finished, position: at, data: data}, [%{end: nil} = run | runs] ->
        [%{run | end: at, status: data.status} | runs]

      _entry, runs ->
        runs
    end)
    |> Enum.reverse()
  end

  # In which one something is, `nil` between two of them.
  defp run_at(tape, position),
    do: Enum.find(tape.runs, &(&1.id < position and &1.end >= position))

  # The kernel

  defp kernel(tape) do
    positions = Enum.map(tape.entries, & &1.position)

    [{positions == Enum.to_list(1..length(positions)), 0, "a position is missing"}] ++
      for(call <- tape.calls, do: {call.ends <= 1, call.id, "a call has two outcomes"}) ++
      for(call <- tape.calls, do: {alternating?(call.moves), call.id, "a call is moved twice"}) ++
      for %{background: true, denied: false} = call <- tape.calls do
        {call.moved == call.id + 1, call.id, "a call for the background is in the foreground"}
      end ++
      for %{position: at, data: %{beside: beside}} when beside != nil <- tape.entries do
        {beside < at and together?(tape.entries, beside, at), at,
         "what a plugin added is in the wrong place"}
      end ++
      for run <- tape.runs,
          run.stop != nil,
          call <- tape.calls,
          call.id > run.stop,
          call.id < run.end do
        {false, call.id, "a call starts in a Run that is being stopped"}
      end
  end

  defp run_entries(tape) do
    for %{type: :run_started, position: at} <- tape.entries do
      {run_at(tape, at) == nil, at, "a Run starts in another one"}
    end ++
      for %{type: :run_finished, position: at, data: data} <- tape.entries do
        {match?(%{end: ^at}, Enum.find(tape.runs, &(&1.id == data.run))), at,
         "a Run ends that isn't open"}
      end ++
      for call <- tape.calls do
        {run_at(tape, call.id) != nil, call.id, "a call without a Run"}
      end ++
      for run <- tape.runs, run.end != nil do
        left = foreground(tape, run.end)
        lost = for %{end: at} = call when at == run.end - 0.5 <- tape.calls, do: call
        cut_off? = run.status in [:cancelled, :crashed]
        {left == [] and (cut_off? or lost == []), run.end, "a Run ends before its calls"}
      end ++
      for run <- tape.runs, run.end != nil do
        {run.stop != nil == (run.status == :cancelled), run.end,
         "a Run is stopped and not cancelled, or the other way round"}
      end
  end

  # Nothing but what was added to the same entry stands between the two.
  defp together?(entries, beside, at) do
    entries
    |> Enum.slice(beside, at - beside - 1)
    |> Enum.all?(fn
      %{type: type, data: data} when type in [:custom_recorded, :assigns_changed] ->
        data.beside >= beside

      %{type: :call_deferred, position: position} ->
        position == beside + 1

      _other ->
        false
    end)
  end

  # What tools set stands beside their results, unless those are denied. The last
  # value counts. No plugin here changes in `c:Shifu.Plugin.apply_entry/2` what is
  # set that way.
  defp assigns(tape, status, runs) do
    ends = Map.new(tape.calls, &{&1.end, &1})
    set = for %{type: :assigns_changed} = entry <- tape.entries, do: entry
    from_tools = for %{data: %{by: tool}} = entry when is_binary(tool) <- set, do: entry
    returned = for {{:assigns, id}, _count} <- runs, do: id
    last = Enum.reduce(set, %{}, &Map.merge(&2, &1.data.assigns))

    for %{position: at, data: %{by: tool, beside: beside}} <- from_tools do
      {match?(
         %{name: ^tool, outcome: outcome} when outcome in [:ok, :error, :unknown],
         ends[beside]
       ), at, "a value is set by a tool without a result"}
    end ++
      for %{outcome: outcome} = call when outcome in [:ok, :error] <- tape.calls,
          call.id in returned do
        {Enum.count(from_tools, &(&1.data.beside == call.end)) == 1, call.id,
         "what a tool sets is missing"}
      end ++
      for {key, value} <- last do
        {Map.fetch(Map.get(status, :assigns, %{}), key) == {:ok, value}, inspect(key),
         "a value isn't the last one that was set"}
      end
  end

  defp open_at(tape, position),
    do: Enum.filter(tape.calls, &(&1.id < position and &1.end >= position))

  defp foreground(tape, position),
    do: tape |> open_at(position) |> Enum.reject(&background?(&1, position))

  defp open_at(tape, position, name),
    do: tape |> open_at(position) |> Enum.filter(&(&1.name == name))

  defp stopping_at?(tape, position),
    do: Enum.any?(tape.runs, &(&1.stop < position and &1.end >= position))

  # The outcome of a call that a stop covers.
  defp stopped?(tape, call), do: call.stopped < call.end or stopped_with_run?(tape, call)

  defp stopped_with_run?(tape, call),
    do: not background?(call, call.end) and stopping_at?(tape, call.end)

  defp runs_of_calls(tape, runs) do
    started = for {{_session, id}, count} <- runs, is_integer(id), into: %{}, do: {id, count}

    for {{:unanswered, tools}, _count} <- runs do
      {false, inspect(tools), "the model is asked without the results of its tools"}
    end ++
      for {{:not_asked_for, results}, _count} <- runs do
        {false, inspect(results), "the model gets results it never asked for"}
      end ++
      for call <- tape.calls, count = started[call.id] do
        # A request to the model is tried again, and sent again if it was cut off.
        {not call.denied and (count == 1 or call.name == "model"), call.id,
         "#{call.name} runs again"}
      end ++
      for %{name: "run_tests", denied: false} = call <- tape.calls do
        {call.moved == call.id + 1, call.id, "tests are in the foreground"}
      end
  end

  # What the Tape says about a tool and what it did. Only where the world looks
  # at that, and says when it did something.
  defp truth(tape, runs) do
    done = for {{:done, id}, _count} <- runs, into: MapSet.new(), do: id

    for %{name: name} = call when name in @tools <- tape.calls,
        done != MapSet.new(),
        says = says(call) do
      {says == :done == call.id in done, call.id, "the Tape says what isn't true"}
    end ++
      for {text, count} <- posted(tape, done) do
        {count == 1, inspect(text), "an answer is there twice"}
      end
  end

  defp says(%{was: :ok}), do: :done
  defp says(%{outcome: :denied}), do: :not_done
  defp says(%{outcome: :error, value: {:not_posted, _reason}}), do: :not_done
  defp says(_call), do: nil

  defp posted(tape, done) do
    tape.calls
    |> Enum.filter(&(&1.source == SlackBridge and &1.id in done))
    |> Enum.frequencies_by(& &1.args["text"])
  end

  # The loop

  defp loop(tape) do
    requests = requests(tape)

    for request <- requests do
      {open_at(tape, request.id, "model") == [], request.id, "two model requests at once"}
    end ++
      for request <- requests do
        {news(tape, request.id) != [], request.id, "the model is asked with nothing new"}
      end ++
      for run <- tape.runs do
        asked = Enum.count(requests, &(run_at(tape, &1.id) == run))

        {asked <= if(run.kind == :model, do: 1, else: 0), run.id,
         "a Run asks the model too often"}
      end ++
      for request <- requests, failed?(tape, request), run = run_at(tape, request.id) do
        {run.status in [nil, :failed, :cancelled], request.id, "a Run goes on after a failure"}
      end ++
      for(
        request <- requests,
        do: {request.moves == [], request.id, "a request in the background"}
      ) ++ tools(tape)
  end

  defp requests(tape), do: Enum.filter(tape.calls, &(&1.source == DefaultLoop))

  # What the model has not seen by then, and should.
  defp news(tape, position) do
    calls = Map.new(tape.calls, &{&1.id, &1})

    answered =
      for %{outcome: :ok} = request <- requests(tape), request.end < position, do: request

    seen = answered |> Enum.map(& &1.id) |> Enum.max(fn -> 0 end)

    for %{position: at} = entry when at > seen and at < position <- tape.all,
        news?(tape, entry, calls[entry.data[:call_id]]),
        not dropped?(tape, entry, position),
        do: at
  end

  defp news?(_tape, %{type: :input_received}, _call), do: true

  # Only after a failure.
  defp news?(tape, %{type: :custom_recorded, data: %{name: "retry_model"}, position: at}, _call),
    do: match?(%{status: :failed}, tape.runs |> Enum.filter(&(&1.end < at)) |> List.last())

  defp news?(_tape, _entry, %{hidden: true}), do: false
  # It is lost with the thread, and that alone opens no Run.
  defp news?(_tape, %{type: :call_finished}, %{value: :restarted, outcome: :unknown}), do: false

  defp news?(_tape, %{type: :call_deferred, position: position}, call),
    do: wakes?(call, position) or asked_by_model?(call)

  defp news?(_tape, %{type: :call_finished, position: position}, call),
    do: call.source != DefaultLoop and wakes?(call, position) and not quiet?(call)

  defp news?(_tape, _entry, _call), do: false

  # Whether it was up to a Run that is over without an answer. Of what came in, that is what
  # was there when the model was asked, and else until the stop.
  defp dropped?(tape, %{type: type, position: at}, position) do
    Enum.any?(cuts(tape), fn {taken, over} ->
      over < position and
        at < if(type == :call_finished or type == :call_deferred, do: over, else: taken)
    end)
  end

  # Up to where inputs are dropped, and where that happens: at the end of a Run, at a stop
  # between two of them, and at one of a request alone.
  defp cuts(tape) do
    requests = requests(tape)

    for run <- tape.runs, run.status in [:cancelled, :failed] do
      request = Enum.find(requests, &(run_at(tape, &1.id) == run))

      taken =
        cond do
          run.kind == :call -> 0
          request != nil -> request.id
          true -> run.stop || run.end
        end

      {taken, run.end}
    end ++
      for(at <- run_stops(tape), run_at(tape, at) == nil, do: {0, at}) ++
      for(%{stopped: at, id: id} when at != nil <- requests, do: {id, at})
  end

  defp asked_by_model?(%{source: {answer, _index}}), do: is_integer(answer)
  defp asked_by_model?(_call), do: false

  # A foreground call that was stopped by itself is news, the Run goes on.
  defp quiet?(call), do: background?(call, call.end) and call.stopped < call.end

  # Stops of the Run or of a request.
  defp loop_stops(tape, position) do
    ids = for request <- requests(tape), do: request.id

    for %{type: :stop_requested, position: at, data: %{target: target}} when at < position <-
          tape.entries,
        target == :run or target in ids,
        do: at
  end

  defp failed?(tape, request),
    do: request.end != nil and request.outcome != :ok and not stopped?(tape, request)

  defp tools(tape) do
    {from_app, tools} =
      for(%{source: {_asked_by, _number}} = call <- tape.calls, do: call)
      |> Enum.split_with(&match?({:app, _id}, &1.source))

    for {source, count} <- Enum.frequencies_by(from_app ++ tools, & &1.source) do
      {count == 1, inspect(source), "a tool starts twice"}
    end ++
      for %{source: {answer, _index}} = tool <- tools do
        request = Enum.find(tape.calls, &(&1.end == answer))

        {Enum.all?(loop_stops(tape, tool.id), &(&1 < request.id)), tool.id,
         "a tool starts after a stop"}
      end ++
      for %{source: {answer, _index}} = tool <- tools do
        {run_at(tape, answer) == run_at(tape, tool.id), tool.id, "a tool starts in another Run"}
      end ++
      for %{denied: false} = tool <- tools do
        {repeats(tools, inputs(tape), tool) < @max_repeats, tool.id, "a tool keeps failing"}
      end ++
      for %{value: {:keeps_failing, count}} = tool <- tools do
        {repeats(tools, inputs(tape), tool) == count, tool.id, "a tool is denied too early"}
      end
  end

  defp inputs(tape),
    do: for(%{type: :input_received, position: position} <- tape.entries, do: position)

  # How often it failed with these arguments since something succeeded.
  defp repeats(tools, inputs, tool) do
    ended = Enum.filter(tools, &(&1.end < tool.id))
    succeeded = for %{outcome: :ok, end: at} <- ended, do: at
    since = Enum.max(succeeded ++ Enum.filter(inputs, &(&1 < tool.id)), fn -> 0 end)

    Enum.count(ended, fn call ->
      call.end > since and call.outcome in [:error, :unknown, :result_denied] and
        {call.name, call.args} == {tool.name, tool.args}
    end)
  end

  # Nothing is left to do.
  defp rest(tape, status) do
    last = length(tape.entries) + 1

    [
      {status.held == [], last, "a call is held for ever"},
      {map_size(status.calls) == 0, last, "a call never ends"},
      {status.broken == [], last, "a plugin breaks"},
      {status.run == nil, last, "the Run never ends"},
      {news(tape, last) == [], last, "the model never sees something"}
    ]
  end

  # The examples

  defp edits(tape), do: Enum.filter(tape.calls, &(&1.name == "edit_file"))

  # When the last change was over, `nil` if there is one going on.
  defp last_edit(tape, position) do
    tape
    |> edits()
    |> Enum.filter(&(&1.id < position and not &1.denied))
    |> Enum.map(& &1.end)
    |> Enum.max(fn -> 0 end)
  end

  # Runs that end by themselves although none of the calls looked at the last
  # change. One that was interrupted by a stop of the Run doesn't count, the next
  # Run has to repeat it. Stopping just the call is a decision against it.
  defp unchecked(tape, calls) do
    for %{type: :run_finished, position: at, data: %{status: :completed}} <- tape.entries,
        edit = last_edit(tape, at),
        edit > 0 and edit < at,
        not Enum.any?(calls, &(&1.id > edit and &1.id < at and looked?(tape, &1, at))),
        do: at
  end

  defp looked?(tape, call, at),
    do: not stopped_with_run?(tape, call) and not (call.outcome == :unknown and call.end < at)

  defp lint(tape) do
    lints = Enum.filter(tape.calls, &(&1.name == "lint"))

    for %{name: "deploy", denied: false} = deploy <- tape.calls do
      edit = last_edit(tape, deploy.id)

      clean? =
        Enum.any?(tape.calls, fn call ->
          call.name == "lint" and call.id > edit and call.end < deploy.id and call.value == []
        end)

      {edit == 0 or clean?, deploy.id, "a change is deployed without a lint"}
    end ++
      for lint <- lints do
        {foreground(tape, lint.id) == [], lint.id, "a lint starts while something else runs"}
      end ++ for(at <- unchecked(tape, lints), do: {false, at, "a change is never linted"})
  end

  defp approval(tape) do
    for %{name: "deploy", denied: false} = deploy <- tape.calls do
      decisions =
        for %{type: :custom_recorded, position: at, data: %{by: :app, name: name, data: data}}
            when at < deploy.id <-
              tape.entries,
            data == Map.take(deploy, [:source, :args]),
            do: name

      {decisions == ["approved"], deploy.id, "nobody approved a deploy"}
    end ++
      for %{denied: false} = edit <- edits(tape) do
        {open_at(tape, edit.id, "deploy") == [], edit.id, "a file changes while it is deployed"}
      end
  end

  defp tests(tape) do
    mine = Enum.filter(tape.calls, &(&1.source == BackgroundTests))
    last = length(tape.entries) + 1

    for tests <- mine do
      others = tape |> open_at(tests.id) |> Enum.filter(&(&1.source == BackgroundTests))
      {others == [], tests.id, "tests run twice at the same time"}
    end ++
      for tests <- mine do
        {open_at(tape, tests.id, "edit_file") == [], tests.id, "tests start during a change"}
      end ++
      for(at <- unchecked(tape, mine), do: {false, at, "a change is never tested"}) ++
      for %{type: :stop_requested, position: at, data: %{stop_id: nil, target: target}} <-
            tape.entries do
        {Enum.any?(mine, &(&1.id == target and &1.stopped == at)), at,
         "a plugin stops a call of others"}
      end ++
      for(tests <- mine, do: {tests.end < last, tests.id, "tests never end"})
  end

  defp backup(tape) do
    for %{source: {answer, _index}, denied: false} = edit <- edits(tape) do
      saved? =
        Enum.any?(tape.calls, fn call ->
          call.name == "backup" and call.id > answer and call.end < edit.id and
            call.was == :ok
        end)

      {saved?, edit.id, "a file changes without a backup"}
    end ++
      for %{source: Backup} = backup <- tape.calls do
        {wanted?(tape, backup.id), backup.id, "a backup nobody needs"}
      end
  end

  # Only the application lets the count start again.
  defp budget(tape) do
    resets =
      for %{type: :custom_recorded, position: at, data: %{by: :app, name: "budget_reset"}} <-
            tape.entries,
          do: at

    sent = for %{name: "model", denied: false} = request <- tape.calls, do: request.id

    for id <- sent do
      since = Enum.max(Enum.filter(resets, &(&1 < id)), fn -> 0 end)
      {Enum.count(sent, &(&1 > since and &1 <= id)) <= @max_requests, id, "a request too many"}
    end
  end

  # A summary is only of what the model has seen, and there is one at a time.
  defp summaries(tape) do
    for %{name: "compact", denied: false} = summary <- tape.calls,
        rule <- summary(tape, summary) do
      rule
    end
  end

  defp summary(tape, %{id: id, args: args}) do
    seen =
      for %{source: DefaultLoop, outcome: :ok, end: ended} = request <- tape.calls,
          ended < id,
          do: request.id

    since =
      for %{type: type, position: at, data: data} <- tape.entries,
          at < id,
          type == :input_received or data[:name] == "compact" or
            (type == :call_finished and tape_name(tape, data.call_id) == "compact" and
               data.outcome == :ok),
          do: at

    tries = for %{name: "compact"} = try <- tape.calls, try.id > Enum.max(since), do: try.id

    [
      {args.upto <= Enum.max(seen, fn -> 0 end), id, "a summary of what the model hasn't seen"},
      {open_at(tape, id, "compact") == [], id, "two summaries at once"},
      {Enum.count(tries, &(&1 <= id)) <= @max_tries, id, "a summary is tried too often"}
    ]
  end

  defp tape_name(tape, id), do: Enum.find(tape.calls, &(&1.id == id)).name

  defp secrets(tape) do
    for call <- tape.calls,
        do: {not (inspect(call.value) =~ "secret"), call.id, "a secret is on the Tape"}
  end

  # The options of the plugins, in their list, aren't redacted.
  defp redacted(tape) do
    for entry <- tape.entries,
        entry.type != :plugins_changed,
        do: {not (inspect(entry.data) =~ "secret"), entry.position, "a secret is on the Tape"}
  end

  # The model asked for a change, and nothing was stopped since.
  defp wanted?(tape, position) do
    Enum.any?(requests(tape), fn request ->
      request.end < position and request.outcome == :ok and
        Enum.any?(request.value.tools, &(&1.name == "edit_file")) and
        Enum.all?(loop_stops(tape, position), &(&1 < request.id))
    end)
  end

  # Without a Run there is nothing to stop but the answers that are left.
  defp run_stops(tape) do
    for %{type: :stop_requested, position: at, data: %{target: :run}} <- tape.entries, do: at
  end

  defp posts(tape) do
    posts = Enum.filter(tape.calls, &(&1.source == SlackBridge))
    last = length(tape.entries) + 1

    {late, answers} =
      Enum.split_with(
        for(%{outcome: :ok, value: %{tools: []}} = request <- requests(tape), do: request),
        &stopped?(tape, &1)
      )

    late = Enum.map(late, & &1.value.text)
    answers = Enum.map(answers, &{&1.end, &1.value.text})

    order = posts |> Enum.map(& &1.args["text"]) |> Enum.reject(&(&1 in late)) |> Enum.dedup()

    [
      {order == for({_at, text} <- answers, text in order, do: text), last,
       "answers are out of order"}
    ] ++
      for post <- posts do
        {open_at(tape, post.id, "slack_post") == [], post.id, "two answers are posted at once"}
      end ++
      for post <- posts do
        {post.args["text"] not in late, post.id, "an answer that came after a stop is posted"}
      end ++
      for {at, text} <- answers,
          problem = post_problem(tape, at, Enum.filter(posts, &(&1.args["text"] == text))) do
        {false, at, problem}
      end
  end

  defp post_problem(tape, answered, []) do
    if Enum.all?(run_stops(tape), &(&1 < answered)), do: "an answer is never posted"
  end

  defp post_problem(tape, answered, [first | _later] = posts) do
    {again, [last]} = Enum.split(posts, -1)
    stops = Enum.filter(run_stops(tape), &(&1 > answered))

    Enum.find_value(
      [
        {Enum.any?(stops, &(&1 < first.id)), "an answer is posted after a stop"},
        {length(posts) > @max_tries, "an answer is tried too often"},
        {Enum.any?(again, &(says(&1) != :not_done or stopped?(tape, &1))),
         "an answer may be posted twice"},
        {length(posts) < @max_tries and given_up?(tape, last), "an answer is given up too early"}
      ],
      fn {wrong?, problem} -> if wrong?, do: problem end
    )
  end

  # It failed, and nobody stopped anything, then or since.
  defp given_up?(tape, post) do
    says(post) == :not_done and not stopped?(tape, post) and not stopping_at?(tape, post.end) and
      not Enum.any?(run_stops(tape), &(&1 > post.end))
  end
end
