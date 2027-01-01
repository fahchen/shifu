defmodule Shifu.World do
  @moduledoc """
  Everything around a Session: the model, the tools and the user.

  `play/2` runs a Session until nothing can happen any more. It does one thing at
  a time: a tool returns, the user sends something, stops, approves, or moves a
  call to the background. Sometimes the user doesn't wait for the Session to
  finish with that. A seed picks what happens.

  Whatever breaks in between, it goes on like an application would: it sends
  again what wasn't answered.

  ## Options

    * `:id`, `:tape`, `:plugins`, `:snapshot_every` - of the Session
    * `:seed` - picks what happens
    * `:plan` - the tools the model asks for in each answer. After the last one
      it asks for none.
    * `:inputs`, `:stops`, `:moves` - how many there may be
    * `:calls` - how often the application starts a tool
    * `:model_errors`, `:post_errors`, `:post_unknowns`, `:findings` - how many
      requests and posts fail, how many posts have an unknown outcome and how
      many lints find something
    * `:summaries` - how often the application asks for a summary, with
      `Shifu.Examples.Compaction`
    * `:summary_errors` - how many of them fail
    * `:secrets` - how many results contain one, for `Shifu.Examples.Guard`
      and `Shifu.Examples.Redactor`
    * `:unknowns` - how many tools can't tell what they did
    * `:crashes` - how many tools break, before or after they did it
    * `:answers` - what the user says to a call that needs approval
    * `:assigns` - how many values the user sets. If there are any, every tool sets
      one with its result, too.
    * `:late` - whether the model answers just when a stop comes in
  """

  import ExUnit.Assertions, only: [flunk: 1]

  import Shifu.SessionCase,
    only: [
      await: 1,
      calls_settled?: 1,
      send_and_wait: 3,
      without_delay: 1,
      worker: 2
    ]

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.Compaction
  alias Shifu.Held
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Runtime
  alias Shifu.Session.Call
  alias Shifu.Tape
  alias Shifu.Toolbox

  @defaults [
    plan: [],
    inputs: 1,
    stops: 0,
    moves: 0,
    calls: 0,
    model_errors: 0,
    summary_errors: 0,
    summaries: 0,
    post_errors: 0,
    post_unknowns: 0,
    findings: 0,
    secrets: 0,
    unknowns: 0,
    crashes: 0,
    assigns: 0,
    answers: ["approved", "denied"],
    late: false
  ]

  @tools ["lint", "search", "edit_file", "deploy", "backup", "slack_post"]

  @doc """
  Plays until nothing is left to do.

  Returns the entries on the Tape, the last status and how often each call ran.
  """
  @spec play(keyword()) :: %{entries: [Entry.t()], status: map(), runs: map()}
  def play(opts) do
    {session, scenario} = Keyword.split(opts, [:id, :tape, :plugins, :snapshot_every])
    {seed, scenario} = Keyword.pop(scenario, :seed, 0)
    scenario = @defaults |> Keyword.merge(scenario) |> Map.new()
    {:ok, runs} = Agent.start_link(fn -> %{} end)

    tape = Tape.new(session[:id], session[:tape])

    world = %{
      id: session[:id],
      options: options(session, tools(runs)),
      scenario: scenario,
      runs: runs,
      tape: tape
    }

    :rand.seed(:exsss, seed)
    send_until(world, fn -> send_and_wait(world.id, "input 1", "do 1") end)
    status = steps(world)
    entries = entries(world)
    # Gone already if it broke in the end.
    _closed = Shifu.close_session(world.id)

    %{entries: entries, status: status, runs: Agent.get(runs, & &1)}
  end

  # The world decides what tools do, also those that plugins bring.
  defp options(session, tools) do
    names = tools |> Map.delete("model") |> Map.keys()

    session
    |> Keyword.update!(:plugins, fn plugins ->
      plugins |> without_delay() |> Enum.concat([{Toolbox, tools: tools}]) |> Held.name()
    end)
    |> Keyword.put(:tools, Map.new(names, &{&1, Toolbox}))
  end

  defp tools(runs) do
    run = [run: fn _args, context -> run(context, runs) end]

    @tools
    |> Map.new(&{&1, run})
    |> Map.put("model", run: &ask(&1, &2, runs), output_schema: DefaultLoop.answer_schema())
    |> Map.put("run_tests", [background: true] ++ run)
  end

  # Counts how often a call runs, and returns what the world tells it to.
  defp run(context, runs) do
    count(runs, {context.session_id, context.call_id})
    wait(context, runs)
  end

  defp wait(context, runs) do
    receive do
      {:world, result, done?} ->
        if done?, do: count(runs, {:done, context.call_id})
        if match?({_kind, _value, _assigns}, result), do: count(runs, {:assigns, context.call_id})
        if result == :break, do: raise("oops"), else: result
    end
  end

  @doc """
  Sums up a conversation for `Shifu.Examples.Compaction`, once the world says so.
  """
  @spec summarize([DefaultLoop.message()]) :: {:ok, String.t()} | {:error, term()}
  def summarize(_messages) do
    receive do
      {:world, result, _done?} -> if result == :break, do: raise("oops"), else: result
    end
  end

  # Models refuse a conversation in which a tool they asked for has no result, or a
  # result has no such tool.
  defp ask(_args, %{session: %{assigns: %{messages: messages}}} = context, runs) do
    answered = for %{role: :tool, source: source} <- messages, do: source

    open =
      for %{role: :assistant, position: position, content: %{tools: tools}} <- messages,
          {_tool, index} <- Enum.with_index(tools, 1),
          {position, index} not in answered,
          do: {position, index}

    asked = for %{role: :assistant, position: position} <- messages, do: position

    # A pair with a module is a plugin that has an alias.
    lost =
      for {{_line, _number} = position, _index} = source <- answered,
          position not in asked,
          do: source

    if open != [], do: count(runs, {:unanswered, open})
    if lost != [], do: count(runs, {:not_asked_for, lost})
    if Compaction in answered, do: count(runs, {:not_asked_for, :summary})
    run(context, runs)
  end

  defp count(runs, key),
    do: Agent.update(runs, &Map.update(&1, key, 1, fn count -> count + 1 end))

  # Has a running call return, and waits until that is written.
  defp return(world, id, worker, result, done?) do
    send(worker, {:world, result, done?})

    Enum.find_value(1..2_000, fn try ->
      # A plugin that broke on the result has to be asked again.
      if rem(try, 10) == 0, do: mend(world)
      over?(world, id, worker) || Process.sleep(1) != :ok
    end) || flunk("the result of #{inspect(id)} was never written")
  end

  # Unless it is tried again, or its node died.
  defp over?(world, id, worker) do
    finished? = &match?(%{type: :call_finished, data: %{call_id: ^id}}, &1)

    # Asking every plugin for the worker costs more than all the rest, so only if it is gone.
    Enum.any?(entries(world), finished?) or
      (not Process.alive?(worker) and worker(world, id) not in [nil, worker]) or
      Names.whereis({:session, world.id}) == nil
  end

  defp steps(world) do
    status = Enum.find_value(1..1_000, fn _step -> step(world) end)
    status || flunk("something could still happen after 1000 steps")
  end

  # The status once nothing can happen any more.
  defp step(world) do
    status = settle(world)

    case events(world, status) do
      [] ->
        status

      events ->
        events |> Enum.random() |> happen(world)
        if :rand.uniform(3) == 1, do: hurry(events, world)
        nil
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
      from_user(world.scenario, status, entries) ++
      decisions(world.scenario, status) ++ resets(status, entries) ++ again(entries)
  end

  defp results(world, status, entries) do
    seen = Agent.get(world.runs, & &1)

    Enum.flat_map(status.calls, fn {id, call} ->
      unsure(id, call, world.scenario, seen) ++
        overloaded(id, call, world.scenario, seen) ++
        returns(id, call, world.scenario, entries)
    end)
  end

  # Only the last one of these in a row is on the Tape.
  defp overloaded(id, %{tool: "model"}, %{model_errors: errors}, seen),
    do: if(Map.get(seen, :overloaded, 0) < errors, do: [{:overloaded, id}], else: [])

  defp overloaded(_id, _call, _scenario, _seen), do: []

  defp unsure(id, call, scenario, seen) do
    for {what, count} <- [unknowns: scenario.unknowns, crashes: scenario.crashes],
        call.tool != "model" and Map.get(seen, what, 0) < count,
        done? <- [true, false],
        do: {what, id, done?}
  end

  defp returns(id, call, scenario, entries) do
    for result <- results_of(call, scenario, entries), do: {:return, id, result}
  end

  defp results_of(%Call{tool: "model"}, scenario, entries) do
    secret = secret(scenario, entries, %{text: "secret #{length(entries)}", tools: []})
    [answer(scenario, entries) | secret]
  end

  defp results_of(%Call{tool: "compact"}, scenario, entries) do
    if values(entries, :too_busy) < scenario.summary_errors,
      do: [{:ok, "summary"}, {:error, :too_busy}],
      else: [{:ok, "summary"}]
  end

  defp results_of(%Call{tool: "lint"}, scenario, entries) do
    if values(entries, ["unused variable"]) < scenario.findings,
      do: [{:ok, []}, {:ok, ["unused variable"]}],
      else: [{:ok, []}]
  end

  defp results_of(%Call{tool: "slack_post"}, scenario, entries) do
    unknowns = values(entries, :no_answer)
    offline = {:not_posted, :offline}

    [{:ok, :posted}] ++
      if(values(entries, offline) < scenario.post_errors, do: [{:error, offline}], else: []) ++
      if(unknowns < scenario.post_unknowns, do: [{:unknown, :no_answer}], else: []) ++
      secret(scenario, entries, "secret") ++
      if(scenario.post_errors > 0, do: secret(scenario, entries, "secret", :error), else: [])
  end

  defp results_of(%Call{}, scenario, entries),
    do: [{:ok, :done} | secret(scenario, entries, "secret") ++ unclear(scenario, entries)]

  defp secret(scenario, entries, value, outcome \\ :ok) do
    kept_out =
      Enum.count(entries, fn %{data: data} ->
        data[:outcome] == :result_denied or match?({:denied, _reason}, data[:value]) or
          data[:name] == "redacted"
      end)

    if kept_out < scenario.secrets, do: [{outcome, value}], else: []
  end

  # What a tool can't tell may hold a secret as well.
  defp unclear(%{unknowns: 0}, _entries), do: []
  defp unclear(scenario, entries), do: secret(scenario, entries, "secret", :unknown)

  defp answer(scenario, entries) do
    count = length(answers(entries))
    {:ok, %{text: "answer #{count}", tools: asked_for(Enum.at(scenario.plan, count, []))}}
  end

  defp asked_for(names), do: Enum.map(names, &%{name: &1, args: %{}})

  defp answers(entries),
    do: for(%{data: %{value: %{tools: _tools} = answer}} <- entries, do: answer)

  defp values(entries, value), do: Enum.count(entries, &(&1.data[:value] == value))

  defp from_user(scenario, status, entries) do
    count = fn what -> Enum.count(entries, &(from_user(&1) == what)) end

    for what <- [:inputs, :stops, :moves, :calls, :assigns, :summaries],
        count.(what) < scenario[what],
        event <- may_do(what, count.(what) + 1, status),
        do: event
  end

  defp from_user(%{type: :input_received, data: %{input_id: "input" <> _id}}), do: :inputs
  defp from_user(%{type: :stop_requested, data: %{stop_id: id}}) when id != nil, do: :stops
  defp from_user(%{type: :call_deferred, data: %{meta: %{by: :user}}}), do: :moves
  defp from_user(%{type: :call_requested, data: %{source: {:app, _id}}}), do: :calls
  defp from_user(%{type: :assigns_changed, data: %{by: :app}}), do: :assigns
  defp from_user(%{data: %{name: "compact", by: :app}}), do: :summaries
  defp from_user(_other), do: nil

  # What waits isn't on the Tape yet.
  defp may_do(what, _number, %{queue: count}) when what in [:inputs, :calls] and count > 0,
    do: []

  defp may_do(:inputs, number, _status), do: [{:input, number}]
  defp may_do(:stops, number, status), do: stops(status, number)
  defp may_do(:moves, _number, status), do: moves(status)

  defp may_do(:calls, number, _status),
    do: for(background <- [nil, true, false], do: {:call, number, background})

  defp may_do(:assigns, number, _status), do: [{:assign, number}]
  defp may_do(:summaries, number, _status), do: [{:compact, number}]

  defp stops(status, id) do
    [
      {:stop, id, :run}
      | for({call_id, %{stopping: false}} <- status.calls, do: {:stop, id, call_id})
    ]
  end

  defp moves(status) do
    for {id, %{mode: :foreground, stopping: false, tool: tool}} <- status.calls,
        tool != "model",
        meta <- [%{by: :user}, %{by: :user, wake: false}],
        do: {:move, id, meta}
  end

  defp decisions(scenario, status) do
    for %{reason: :needs_approval, entry: %{data: data}} <- status.held,
        answer <- scenario.answers,
        do: {:decide, answer, Map.take(data, [:source, :args])}
  end

  # The application agrees to go on.
  defp resets(status, entries) do
    count = Enum.count(entries, &match?(%{data: %{name: "budget_reset"}}, &1))
    for %{reason: :over_budget} <- status.held, do: {:reset, count + 1}
  end

  # It has the model asked again if a plugin has denied its answer.
  defp again(entries) do
    count = Enum.count(entries, &match?(%{data: %{name: "retry_model"}}, &1))
    outcomes = for %{type: :call_finished, data: data} <- entries, do: data.outcome

    if match?(%{type: :run_finished, data: %{status: :failed}}, List.last(entries)) and
         List.last(outcomes) == :result_denied,
       do: [{:again, count + 1}],
       else: []
  end

  # Having it happen

  # If the worker is gone, something broke since the last look. The next one shows
  # what is left.
  defp happen({:return, id, result}, world) do
    with worker when worker != nil <- worker(world, id),
         do: return(world, id, worker, sets(result, id, world), ok?(result))
  end

  defp happen({what, id, done?}, world) when what in [:unknowns, :crashes] do
    with worker when worker != nil <- worker(world, id) do
      count(world.runs, what)
      result = if what == :unknowns, do: {:unknown, :no_answer}, else: :break
      return(world, id, worker, sets(result, id, world), done?)
    end
  end

  defp happen({:overloaded, id}, world) do
    with worker when worker != nil <- worker(world, id) do
      count(world.runs, :overloaded)
      return(world, id, worker, sets({:error, :overloaded}, id, world), false)
    end
  end

  defp happen({:stop, _number, _target} = event, %{scenario: %{late: true}} = world) do
    answer_after(world, fn -> tell(world.id, event) end)
    # It may not have got through.
    send_until(world, fn -> tell(world.id, event) end)
  end

  defp happen(event, world), do: send_until(world, fn -> tell(world.id, event) end)

  defp ok?(result), do: match?({:ok, _value}, result)

  # What a tool returns, with a value for `assigns` that says which call it was.
  defp sets({kind, value}, id, %{scenario: %{assigns: count}}) when count > 0,
    do: {kind, value, assigns: %{:latest => {id, value}, kind => id}}

  defp sets(result, _id, _world), do: result

  @doc false
  # The stop is first in the queue of the thread, and the answer is right behind.
  # Public, so that a test can ask for it in a Session that is gone: only a kill in
  # time would get there otherwise.
  @spec answer_after(map(), (-> term())) :: term()
  def answer_after(world, stop) do
    thread = Names.whereis({:thread, world.id})
    %{calls: calls} = Shifu.status(world.id)
    entries = entries(world)
    :ok = :sys.suspend(thread)
    task = Task.async(stop)
    queued(thread, 1)

    for {id, %{tool: "model"}} <- calls,
        worker = worker(world, id),
        do: send(worker, {:world, answer(world.scenario, entries), false})

    :ok = :sys.resume(thread)
    Task.await(task)
  catch
    # What was waited for and never came is a failure, not a broken world.
    _kind, broken when not is_struct(broken, ExUnit.AssertionError) -> :ok
  end

  defp queued(thread, count) do
    await(fn ->
      {:message_queue_len, waiting} = Process.info(thread, :message_queue_len)
      waiting >= count
    end)
  end

  defp tell(session, {:input, number}),
    do: pushed(session, {:user, "do #{number}"}, id: "input #{number}")

  defp tell(session, {:stop, number, target}), do: Shifu.stop(session, "stop #{number}", target)
  defp tell(session, {:move, id, meta}), do: Shifu.background(session, id, meta)

  defp tell(session, {:call, number, background}) do
    opts = [id: "call #{number}", background: background]
    pushed(session, {:call, "search", %{for: number}}, opts)
  end

  defp tell(session, {:decide, answer, decision}),
    do: Shifu.append(session, {answer, decision}, Entry.custom_recorded(answer, decision))

  defp tell(session, {:assign, number}),
    do:
      Shifu.append(
        session,
        "assign #{number}",
        Entry.assigns_changed(%{latest: :user, user: number})
      )

  defp tell(session, {:reset, number}),
    do: Shifu.append(session, "reset #{number}", Entry.custom_recorded("budget_reset", nil))

  defp tell(session, {:again, number}),
    do: Shifu.append(session, "again #{number}", DefaultLoop.retry_model())

  defp tell(session, {:compact, number}),
    do: Shifu.append(session, "compact #{number}", Compaction.compact())

  # It may have to wait for the next Run, which is no reason for the world to wait. If it is
  # gone with the thread before that, it isn't on the Tape, and is sent again.
  defp pushed(session, what, opts) do
    {:ok, ref} = Shifu.push(session, what, opts)

    with {:error, :timeout} <- Shifu.await_reply(ref, 5) do
      if match?(%{queue: count} when count > 0, Shifu.status(session)),
        do: :ok,
        else: {:error, :timeout}
    end
  end

  # Without an answer it may or may not have arrived, so it is sent again.
  defp send_until(world, fun) do
    answered = Enum.find_value(1..2_000, &attempt(world, fun, &1))
    {:answered, answer} = answered || flunk("never got an answer: #{inspect(fun)}")
    answer
  end

  defp attempt(world, fun, try) do
    case patiently(world, Task.async(fun)) do
      {:error, _reason} ->
        if rem(try, 10) == 1, do: mend(world)
        restart(world)
        nil

      answer ->
        {:answered, answer}
    end
  end

  # The answer waits for a plugin that broke until that has been asked again.
  defp patiently(world, task) do
    case Task.yield(task, 10) do
      {:ok, answer} ->
        answer

      nil ->
        mend(world)
        patiently(world, task)
    end
  end

  # Starts the Session if it isn't there. After a crash its name may still be
  # taken for a moment.
  defp restart(world) do
    if Names.whereis({:session, world.id}) == nil, do: Shifu.start_session(world.options)
    Process.sleep(1)
  end

  # Faster than waiting until the Session does that by itself.
  defp mend(world), do: Shifu.ask_again(world.id)

  # Waits until the Session has done what it can by itself, and returns its
  # status.
  defp settle(world) do
    status = Enum.find_value(1..2_000, &settled(world, &1))
    status || flunk("the Session never settled: #{inspect(Shifu.status(world.id))}")
  end

  # The same before and after, or something came in between.
  defp settled(world, try) do
    with %{state: :ready, broken: []} = status <- Shifu.status(world.id),
         true <- quiet?(world),
         ^status <- Shifu.status(world.id) do
      status
    else
      _busy ->
        if rem(try, 10) == 1, do: mend(world)
        restart(world)
        nil
    end
  end

  @doc false
  # Public, so that a test can ask about a Session that has no thread right now.
  #
  # What a plugin has told the thread meanwhile may have started something there, so that
  # is looked at after the plugins. It is also looked at before them, which is a lot cheaper
  # than asking them all in vain.
  @spec quiet?(%{:id => String.t(), optional(atom()) => term()}) :: boolean()
  def quiet?(%{id: id} = world),
    do: thread_quiet?(id) and calls_settled?(world) and thread_quiet?(id)

  defp thread_quiet?(id) do
    %{runtime: runtime} = :sys.get_state(Names.whereis({:thread, id}))

    not runtime.advancing? and runtime.group == nil and Runtime.current?(runtime) and
      Enum.all?(runtime.calls.open, fn {_id, open} -> open.status == :running end)
  catch
    :exit, _gone -> false
  end

  # Read without the faults that are meant for the Session.
  defp entries(%{tape: %{opts: opts} = tape}) do
    adapter = Keyword.get(opts, :adapter, Tape.Memory)
    {:ok, lines} = Tape.read(%{tape | adapter: adapter})
    # Nothing here starts a fork.
    ["main"] = Map.keys(lines)
    lines["main"]
  end
end
