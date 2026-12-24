defmodule Shifu.World do
  @moduledoc """
  Everything around a Session: the model, the tools and the user.

  `play/2` runs a Session until nothing can happen any more. It does one thing at
  a time: a tool returns, the user sends something, stops, approves, or moves a
  call to the background. Sometimes the user doesn't wait for the Session to
  finish with that. A seed picks what happens.

  Whatever breaks in between, it goes on like an application would: it sends
  again what wasn't answered and settles unknown outcomes.

  ## Options

    * `:id`, `:tape`, `:plugins`, `:snapshot_every` - of the Session
    * `:seed` - picks what happens
    * `:plan` - the tools the model asks for in each answer. After the last one
      it asks for none.
    * `:inputs`, `:stops`, `:moves` - how many there may be
    * `:model_errors`, `:post_errors`, `:post_unknowns`, `:findings` - how many
      requests and posts fail, how many posts have an unknown outcome and how
      many lints find something
    * `:secrets` - how many results contain one, for `Shifu.Examples.Guard`
    * `:unknowns` - how many tools can't tell what they did. The application
      looks, and says what is true or that it can't find out.
    * `:finds_out` - whether the tools can tell afterwards
    * `:answers` - what the user says to a call that needs approval
    * `:drop_on_stop` - whether the model gives up its answer to a stop. By
      default it does.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Names
  alias Shifu.Session.Call
  alias Shifu.Tape
  alias Shifu.Toolbox

  @defaults [
    plan: [],
    inputs: 1,
    stops: 0,
    moves: 0,
    model_errors: 0,
    post_errors: 0,
    post_unknowns: 0,
    findings: 0,
    secrets: 0,
    unknowns: 0,
    finds_out: false,
    answers: ["approved", "denied"],
    drop_on_stop: true
  ]

  # Safe to run again if the result is lost.
  @safe ["lint", "search"]
  @unsafe ["edit_file", "deploy", "run_tests", "backup", "slack_post"]

  @doc """
  Plays until nothing is left to do.

  Returns the entries on the Tape, the last status, how often each call ran and
  whether the model gives up its answer to a stop.
  """
  @spec play(keyword()) :: %{
          entries: [Entry.t()],
          status: map(),
          runs: map(),
          drop_on_stop: boolean()
        }
  def play(opts) do
    {session, scenario} = Keyword.split(opts, [:id, :tape, :plugins, :snapshot_every])
    {seed, scenario} = Keyword.pop(scenario, :seed, 0)
    scenario = @defaults |> Keyword.merge(scenario) |> Map.new()
    {:ok, runs} = Agent.start_link(fn -> %{} end)

    tape = Tape.new(session[:id], session[:tape])

    world = %{
      agent: Shifu.agent(session[:id]),
      id: session[:id],
      options: options(session, tools(runs, scenario, tape)),
      scenario: scenario,
      runs: runs,
      tape: tape
    }

    :rand.seed(:exsss, seed)
    send_until(world, fn -> Shifu.send_input(world.agent, "input 1", "do 1") end)
    status = turns(world)
    entries = entries(world)
    # Gone already if it broke in the end.
    _closed = Shifu.close_session(world.id)

    %{
      entries: entries,
      status: status,
      runs: Agent.get(runs, & &1),
      drop_on_stop: scenario.drop_on_stop
    }
  end

  # The world decides what tools do, also those that plugins bring.
  defp options(session, tools) do
    names = tools |> Map.delete("model") |> Map.keys()

    session
    |> Keyword.update!(:plugins, &Enum.concat(&1, [{Toolbox, tools: tools}]))
    |> Keyword.put(:tools, Map.new(names, &{&1, Toolbox}))
  end

  defp tools(runs, scenario, tape) do
    answer = fn -> answer(scenario, entries(%{tape: tape})) end
    model = [run: &ask(&1, &2, runs), recover: :retry]
    model = model ++ if(scenario.drop_on_stop, do: [drop_on_stop: true], else: late(answer))
    recover = if scenario.finds_out, do: &look(&1, &2, &3, runs), else: :unknown

    safe = for name <- @safe, do: {name, tool(runs, :retry)}
    unsafe = for name <- @unsafe, do: {name, tool(runs, recover)}
    background = [run: &run_in_background(&1, &2, runs)]

    [{"model", model} | safe ++ unsafe]
    |> Map.new()
    |> Map.update!("run_tests", &Keyword.merge(&1, background))
  end

  defp tool(runs, recover) do
    [
      run: fn _args, context -> run(context, runs) end,
      recover: recover,
      cancel: fn _ref, _context -> :cancelled end
    ]
  end

  # A model that keeps its answer. It is always done just before it is cancelled.
  defp late(answer) do
    [
      cancel: fn _ref, context ->
        with worker when worker != nil <-
               Names.whereis({:call, context.session_id, context.call_id}),
             do: return(worker, answer.())

        :cancelled
      end
    ]
  end

  # Counts how often a call runs, and returns what the world tells it to.
  defp run(context, runs) do
    count(runs, {context.session_id, context.call_id})
    wait(context, runs)
  end

  defp run_in_background(_args, context, runs) do
    count(runs, {context.session_id, context.call_id})
    note = %{note: "the tests run in the background"}
    Shifu.background(context, note, fn -> wait(context, runs) end)
  end

  defp wait(context, runs) do
    receive do
      {:world, result, done?} ->
        if done?, do: count(runs, {:done, context.call_id})
        result
    end
  end

  # Models refuse a conversation in which a tool they asked for has no result.
  defp ask(_args, %{session: %{assigns: %{messages: messages}}} = context, runs) do
    answered = for %{role: :tool, source: source} <- messages, do: source

    open =
      for %{role: :assistant, position: position, content: %{tools: tools}} <- messages,
          {_tool, index} <- Enum.with_index(tools, 1),
          {position, index} not in answered,
          do: {position, index}

    if open != [], do: count(runs, {:unanswered, open})
    run(context, runs)
  end

  defp look(_args, _ref, context, runs) do
    if Agent.get(runs, &is_map_key(&1, {:done, context.call_id})),
      do: {:ok, :found},
      else: {:error, :not_there}
  end

  defp count(runs, key),
    do: Agent.update(runs, &Map.update(&1, key, 1, fn count -> count + 1 end))

  # Has a running call return, and waits until that is written. A plugin that broke
  # on the result has to be asked again.
  defp return(worker, result, done? \\ false, ask_again \\ fn -> :ok end) do
    monitor = Process.monitor(worker)
    send(worker, {:world, result, done?})
    left(worker, monitor, ask_again)
  end

  # It leaves once the result is on the Tape, or because its node died.
  defp left(worker, monitor, ask_again) do
    receive do
      {:DOWN, ^monitor, :process, ^worker, _reason} -> :ok
    after
      50 ->
        ask_again.()
        left(worker, monitor, ask_again)
    end
  end

  defp turns(world) do
    status = settle(world)

    case events(world, status) do
      [] ->
        status

      events ->
        events |> Enum.random() |> happen(world)
        if :rand.uniform(3) == 1, do: hurry(events, world)
        turns(world)
    end
  end

  # Users don't wait until the Session has nothing left to do.
  defp hurry(events, world) do
    case Enum.filter(events, &(elem(&1, 0) in [:input, :stop, :move])) do
      [] -> :ok
      events -> events |> Enum.random() |> happen(world)
    end
  end

  # What can happen now

  defp events(world, status) do
    entries = entries(world)

    results(world, status, entries) ++
      from_user(world.scenario, status, entries) ++ decisions(world.scenario, status)
  end

  defp results(world, status, entries) do
    seen = Agent.get(world.runs, & &1)

    Enum.flat_map(status.calls, fn {id, call} ->
      if is_map_key(status.unknown, id),
        do: settle_unknown(id, is_map_key(seen, {:done, id})),
        else: unsure(id, call, world.scenario, seen) ++ returns(id, call, world.scenario, entries)
    end)
  end

  # The application looks, and may not find out.
  defp settle_unknown(id, true), do: [{:finish, id, {:ok, :found}}, {:finish, id, :unknown}]

  defp settle_unknown(id, false),
    do: [{:finish, id, {:error, :not_there}}, {:finish, id, :unknown}, {:retry, id}]

  defp unsure(id, call, scenario, seen) do
    if call.tool != "model" and Map.get(seen, :unknowns, 0) < scenario.unknowns,
      do: [{:unsure, id, true}, {:unsure, id, false}],
      else: []
  end

  defp returns(id, call, scenario, entries) do
    Enum.map(results_of(call, scenario, entries), fn
      # The application says so while it still runs.
      :unknown -> {:finish, id, :unknown}
      result -> {:return, id, result}
    end)
  end

  defp results_of(%Call{tool: "model"}, scenario, entries) do
    answer = answer(scenario, entries)

    if(values(entries, :overloaded) < scenario.model_errors,
      do: [answer, {:error, :overloaded}],
      else: [answer]
    ) ++
      secret(scenario, entries, %{text: "secret", tools: []})
  end

  defp results_of(%Call{tool: "lint"}, scenario, entries) do
    if values(entries, ["unused variable"]) < scenario.findings,
      do: [{:ok, []}, {:ok, ["unused variable"]}],
      else: [{:ok, []}]
  end

  defp results_of(%Call{tool: "slack_post"}, scenario, entries) do
    unknowns = Enum.count(entries, &(&1.data[:outcome] == :unknown))

    [{:ok, :posted}] ++
      if(values(entries, :offline) < scenario.post_errors, do: [{:error, :offline}], else: []) ++
      if(unknowns < scenario.post_unknowns, do: [:unknown], else: []) ++
      secret(scenario, entries, :secret) ++
      if(scenario.post_errors > 0, do: secret(scenario, entries, :secret, :error), else: [])
  end

  defp results_of(%Call{}, scenario, entries),
    do: [{:ok, :done} | secret(scenario, entries, :secret)]

  defp secret(scenario, entries, value, outcome \\ :ok) do
    denied = Enum.count(entries, &(&1.data[:outcome] == :result_denied))
    if denied < scenario.secrets, do: [{outcome, value}], else: []
  end

  defp answer(scenario, entries) do
    count = length(answers(entries))
    {:ok, %{text: "answer #{count}", tools: tools(Enum.at(scenario.plan, count, []))}}
  end

  defp tools(names), do: Enum.map(names, &%{name: &1, args: %{}})

  defp answers(entries),
    do: for(%{data: %{value: %{tools: _tools} = answer}} <- entries, do: answer)

  defp values(entries, value), do: Enum.count(entries, &(&1.data[:value] == value))

  defp from_user(scenario, status, entries) do
    inputs = for %{type: :input_received, data: %{input_id: "input" <> _id}} <- entries, do: 1
    stops = for %{type: :stop_requested, data: %{stop_id: id}} when id != nil <- entries, do: 1
    # A plugin moves calls with a note, the user without.
    moves =
      for %{type: :call_deferred, data: %{meta: meta}} when not is_map_key(meta, :note) <-
            entries,
          do: 1

    List.flatten([
      if(length(inputs) < scenario.inputs, do: [{:input, length(inputs) + 1}], else: []),
      if(length(stops) < scenario.stops, do: stops(status, length(stops) + 1), else: []),
      if(length(moves) < scenario.moves, do: moves(status), else: [])
    ])
  end

  defp stops(status, id) do
    [
      {:stop, id, :run}
      | for({call_id, %{stopping: false}} <- status.calls, do: {:stop, id, call_id})
    ]
  end

  defp moves(status) do
    for {id, %{mode: :foreground, stopping: false, tool: tool}} <- status.calls,
        tool != "model",
        meta <- [%{}, %{wake: false}],
        do: {:move, id, meta}
  end

  defp decisions(scenario, status) do
    for %{reason: :needs_approval, entry: %{data: data}} <- status.held,
        answer <- scenario.answers,
        do: {:decide, answer, Map.take(data, [:source, :args])}
  end

  # Having it happen

  # If the worker is gone, something broke since the last look. The next one shows
  # what is left.
  defp happen({:return, id, result}, world) do
    with worker when worker != nil <- Names.whereis({:call, world.id, id}),
         do: return(worker, result, match?({:ok, _value}, result), fn -> mend(world) end)
  end

  defp happen({:unsure, id, done?}, world) do
    with worker when worker != nil <- Names.whereis({:call, world.id, id}) do
      note(world, :unknowns)
      return(worker, :unknown, done?, fn -> mend(world) end)
    end
  end

  # Without an answer it may be running already, so it is not asked for twice.
  defp happen({:retry, id}, world) do
    note(world, {:retried, id})
    Shifu.retry(world.agent, id)
  end

  defp happen(event, world), do: send_until(world, fn -> tell(world.agent, event) end)

  defp note(world, key), do: count(world.runs, key)

  defp tell(agent, {:finish, id, result}), do: Shifu.finish(agent, id, result)

  defp tell(agent, {:input, number}),
    do: Shifu.send_input(agent, "input #{number}", "do #{number}")

  defp tell(agent, {:stop, number, target}), do: Shifu.stop(agent, "stop #{number}", target)
  defp tell(agent, {:move, id, meta}), do: Shifu.background(agent, id, meta)

  defp tell(agent, {:decide, answer, decision}),
    do: Shifu.append(agent, {answer, decision}, Entry.custom(answer, decision))

  # Without an answer it may or may not have arrived, so it is sent again.
  defp send_until(world, fun, left \\ 2_000) when left > 0 do
    with {:error, _reason} <- fun.() do
      if rem(left, 10) == 0, do: mend(world)
      restart(world)
      send_until(world, fun, left - 1)
    end
  end

  # Starts the Session if it isn't there. After a crash its name may still be
  # taken for a moment.
  defp restart(world) do
    if Names.whereis({:session, world.id}) == nil, do: Shifu.start_session(world.options)
    Process.sleep(1)
  end

  # Faster than waiting until the Session does that by itself.
  defp mend(world), do: Shifu.ask_again(world.agent)

  # Waits until the Session has done what it can by itself, and returns its
  # status.
  defp settle(world, left \\ 2_000) when left > 0 do
    # The same before and after, or something came in between.
    with %{state: :ready, broken: []} = status <- Shifu.status(world.agent),
         true <- quiet?(world),
         ^status <- Shifu.status(world.agent) do
      status
    else
      _busy ->
        if rem(left, 10) == 0, do: mend(world)
        restart(world)
        settle(world, left - 1)
    end
  end

  defp quiet?(%{agent: agent}) do
    %{runtime: runtime} = :sys.get_state(agent)

    not runtime.advancing? and runtime.kernel != nil and runtime.later == nil and
      Enum.all?(runtime.calls.open, fn {_id, open} ->
        open.status in [:running, :unknown, :retrying]
      end)
  catch
    :exit, _gone -> false
  end

  # Read without the faults that are meant for the Session.
  defp entries(%{tape: %{opts: opts} = tape}) do
    adapter = Keyword.get(opts, :adapter, Tape.Memory)
    {:ok, entries} = Tape.read(%{tape | adapter: adapter})
    entries
  end
end
