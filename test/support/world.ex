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
    * `:answers` - what the user says to a call that needs approval
    * `:drop_on_stop` - whether the model gives up its answer to a stop. By
      default it does.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Names
  alias Shifu.Session.Call
  alias Shifu.Tape

  @defaults [
    plan: [],
    inputs: 1,
    stops: 0,
    moves: 0,
    model_errors: 0,
    post_errors: 0,
    post_unknowns: 0,
    findings: 0,
    answers: ["approved", "denied"],
    drop_on_stop: true
  ]

  # Safe to run again if the result is lost.
  @safe ["lint", "search"]
  @unsafe ["edit_file", "deploy", "run_tests", "backup", "slack_post"]

  defmodule Tool do
    @moduledoc """
    Counts how often a call runs, and returns what the world tells it to.
    """

    @behaviour Shifu.Executor

    @impl Shifu.Executor
    def run(_args, context) do
      key = {context.session_id, context.call_id}
      Agent.update(context.opts[:runs], &Map.update(&1, key, 1, fn count -> count + 1 end))
      if context.opts[:model], do: check_conversation(context)

      receive do
        {:world, result} -> result
      end
    end

    @impl Shifu.Executor
    def recover(_args, _ref, context), do: context.opts[:recover]

    @impl Shifu.Executor
    def cancel(_ref, _context), do: :cancelled

    @doc "Has a running call return, and waits until that is written."
    @spec return(pid(), term()) :: :ok
    def return(worker, result) do
      monitor = Process.monitor(worker)
      send(worker, {:world, result})

      # It leaves once the result is on the Tape, or because its node died.
      receive do
        {:DOWN, ^monitor, :process, ^worker, _reason} -> :ok
      end
    end

    # Models refuse a conversation in which a tool they asked for has no result.
    defp check_conversation(%{session: %{assigns: %{messages: messages}}} = context) do
      answered = for %{role: :tool, source: source} <- messages, do: source

      open =
        for %{role: :assistant, position: position, content: %{tools: tools}} <- messages,
            {_tool, index} <- Enum.with_index(tools, 1),
            {position, index} not in answered,
            do: {position, index}

      if open != [], do: Agent.update(context.opts[:runs], &Map.put(&1, {:unanswered, open}, 1))
    end
  end

  defmodule Model do
    @moduledoc """
    A tool that gives up its answer to a stop.
    """

    @behaviour Shifu.Executor

    @impl Shifu.Executor
    defdelegate run(args, context), to: Tool

    @impl Shifu.Executor
    defdelegate recover(args, ref, context), to: Tool

    @impl Shifu.Executor
    def drop_on_stop?, do: true
  end

  defmodule LateModel do
    @moduledoc """
    A tool that keeps its answer. It is always done just before it is cancelled.
    """

    @behaviour Shifu.Executor

    @impl Shifu.Executor
    defdelegate run(args, context), to: Tool

    @impl Shifu.Executor
    defdelegate recover(args, ref, context), to: Tool

    @impl Shifu.Executor
    def cancel(_ref, context) do
      call = {:call, context.session_id, context.call_id}

      with worker when worker != nil <- Names.whereis(call),
           do: Tool.return(worker, context.opts[:answer].())

      :cancelled
    end
  end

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
      options: [executors: executors(runs, scenario, tape)] ++ session,
      scenario: scenario,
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

  defp executors(runs, scenario, tape) do
    module = if scenario.drop_on_stop, do: Model, else: LateModel
    answer = fn -> answer(scenario, entries(%{tape: tape})) end
    model = {module, runs: runs, recover: :retry, model: true, answer: answer}
    safe = for name <- @safe, do: {name, {Tool, runs: runs, recover: :retry}}
    unsafe = for name <- @unsafe, do: {name, {Tool, runs: runs, recover: :unknown}}
    Map.new([{"model", model} | safe ++ unsafe])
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

    results(world.scenario, status, entries) ++
      from_user(world.scenario, status, entries) ++ decisions(world.scenario, status)
  end

  defp results(scenario, status, entries) do
    for {id, call} <- status.calls, result <- results_of(call, scenario, entries) do
      if id in status.unknown or result == :unknown,
        do: {:finish, id, result},
        else: {:return, id, result}
    end
  end

  defp results_of(%Call{executor: "model"}, scenario, entries) do
    answer = answer(scenario, entries)

    if count(entries, :overloaded) < scenario.model_errors,
      do: [answer, {:error, :overloaded}],
      else: [answer]
  end

  defp results_of(%Call{executor: "lint"}, scenario, entries) do
    if count(entries, ["unused variable"]) < scenario.findings,
      do: [{:ok, []}, {:ok, ["unused variable"]}],
      else: [{:ok, []}]
  end

  defp results_of(%Call{executor: "slack_post"}, scenario, entries) do
    unknowns = Enum.count(entries, &(&1.data[:outcome] == :unknown))

    [{:ok, :posted}] ++
      if(count(entries, :offline) < scenario.post_errors, do: [{:error, :offline}], else: []) ++
      if(unknowns < scenario.post_unknowns, do: [:unknown], else: [])
  end

  defp results_of(%Call{}, _scenario, _entries), do: [{:ok, :done}]

  defp answer(scenario, entries) do
    count = length(answers(entries))
    {:ok, %{text: "answer #{count}", tools: tools(Enum.at(scenario.plan, count, []))}}
  end

  defp tools(names), do: Enum.map(names, &%{name: &1, args: %{}})

  defp answers(entries),
    do: for(%{data: %{value: %{tools: _tools} = answer}} <- entries, do: answer)

  defp count(entries, value), do: Enum.count(entries, &(&1.data[:value] == value))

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
    for {id, %{mode: :foreground, stopping: false, executor: executor}} <- status.calls,
        executor != "model",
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
         do: Tool.return(worker, result)
  end

  defp happen(event, world), do: send_until(world, fn -> tell(world.agent, event) end)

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

  # Waits until the Session has done what it can by itself, and returns its
  # status.
  defp settle(world, left \\ 2_000) when left > 0 do
    # The same before and after, or something came in between.
    with %{state: :ready} = status <- Shifu.status(world.agent),
         true <- quiet?(world.agent),
         ^status <- Shifu.status(world.agent) do
      status
    else
      _busy ->
        restart(world)
        settle(world, left - 1)
    end
  end

  defp quiet?(agent) do
    %{runtime: runtime} = :sys.get_state(agent)

    not runtime.advancing? and runtime.kernel != nil and
      Enum.all?(runtime.calls.open, fn {_id, open} -> open.status in [:running, :unknown] end)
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
