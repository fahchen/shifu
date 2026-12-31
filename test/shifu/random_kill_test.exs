defmodule Shifu.RandomKillTest do
  @moduledoc """
  Inputs, tool calls and rewinds while the agent, the branch, the writer and a plugin are
  killed at random. The seed of a failure is in its message.
  """

  use Shifu.SessionCase, async: true

  # Excluded to see what the other tests cover by themselves.
  @moduletag :random

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Kernel.Names

  # One call for each input that has none yet, and the end of a Run.
  defmodule Recorder do
    @moduledoc false
    use Shifu.Plugin

    alias Shifu.Plugin

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :input_received, data: %{input_id: id}}),
      do: Plugin.put_private(session, :inputs, [id | Map.get(session.private, :inputs, [])])

    def apply_entry(session, %{type: :call_requested}),
      do: Plugin.put_private(session, :called, Map.get(session.private, :called, 0) + 1)

    def apply_entry(session, _entry), do: session

    @impl Shifu.Plugin
    def propose(session) do
      inputs = session.private |> Map.get(:inputs, []) |> Enum.reverse()
      called = Map.get(session.private, :called, 0)

      cond do
        called < length(inputs) ->
          {:ok, [Plugin.call("work", %{"for" => Enum.at(inputs, called)})]}

        session.run != nil and Enum.all?(session.calls, fn {_id, call} -> call.outcome end) ->
          {:ok, [Shifu.Entry.run_finished(:done)]}

        true ->
          :pass
      end
    end
  end

  @seeds 5
  @inputs 12

  for round <- 1..@seeds do
    test "nothing is lost or done twice, round #{round}", context do
      seed = :erlang.phash2({ExUnit.configuration()[:seed], unquote(round)})
      :rand.seed(:exsss, seed)
      # A failure has to be reproducible also if it ends the test run.
      # credo:disable-for-next-line Credo.Check.Refactor.IoPuts
      IO.puts("random kills, round #{unquote(round)}: seed #{seed}")

      runs = start_supervised!({Agent, fn -> [] end})

      run = fn args, context ->
        Agent.update(runs, &[context.call_id | &1])
        {:ok, args["for"]}
      end

      session = start(context, plugins: [Recorder], toolbox: %{"work" => [run: run]})
      killer = spawn_link(fn -> kill_at_random(context, 8) end)
      monitor = Process.monitor(killer)

      # Spread over the time the kills take, and longer.
      for id <- 1..@inputs do
        Process.sleep(:rand.uniform(8) - 1)
        send_until(context, session, id, seed)
        if :rand.uniform(3) == 1, do: rewind_until(session, id, seed)
      end

      assert_receive {:DOWN, ^monitor, :process, ^killer, _reason}, 30_000
      status = settle(context, session, seed)

      check(context, status, Agent.get(runs, & &1), seed)
    end
  end

  @forks 4

  for round <- 1..@seeds do
    test "forks lose nothing and do nothing twice, round #{round}", context do
      seed = :erlang.phash2({ExUnit.configuration()[:seed], :forks, unquote(round)})
      :rand.seed(:exsss, seed)
      # A failure has to be reproducible also if it ends the test run.
      # credo:disable-for-next-line Credo.Check.Refactor.IoPuts
      IO.puts("random kills with forks, round #{unquote(round)}: seed #{seed}")

      session =
        start(context,
          plugins: [DefaultLoop],
          toolbox: Shifu.Forked.toolbox(self())
        )

      killer = spawn_link(fn -> kill_at_random(context, 8) end)
      monitor = Process.monitor(killer)

      for id <- 1..@forks do
        Process.sleep(:rand.uniform(8) - 1)
        retry(seed, "fork #{id}", fn -> Shifu.fork(session, "task #{id}", id: id) end)
        if :rand.uniform(2) == 1, do: kill_a_fork(context)
        send_until(context, session, id, seed)
      end

      assert_receive {:DOWN, ^monitor, :process, ^killer, _reason}, 30_000
      await(fn -> Enum.all?(1..@forks, &Shifu.Forked.outcome(context, &1)) end, 2_000)
      _status = settle(context, session, seed)
      check_forks(context, seed)
    end
  end

  # One line at most once.
  defp kill_a_fork(context) do
    with [_first | _rest] = names <- open_forks(context),
         name = Enum.random(names),
         false <- Process.get({:killed, name}, false),
         pid when pid != nil <- Names.whereis({:branch, {context.id, name}}) do
      Process.put({:killed, name}, true)
      Process.exit(pid, :kill)
    end
  end

  defp open_forks(context) do
    GenServer.call(Shifu.thread(context.id), :forks)
  catch
    :exit, _restarting -> []
  end

  defp retry(seed, what, fun, left \\ 400)

  defp retry(seed, what, fun, 0),
    do: flunk("seed #{seed}: #{what} is never written, the last answer is #{inspect(fun.())}")

  defp retry(seed, what, fun, left) do
    with {:error, _reason} <- fun.() do
      Process.sleep(5)
      retry(seed, what, fun, left - 1)
    end
  end

  defp check_forks(context, seed) do
    entries = Shifu.Forked.tape(context)
    lines = Enum.group_by(entries, & &1.line)
    message = "seed #{seed}: #{inspect(Enum.map(entries, &{Entry.position(&1), &1.type}))}"

    for {_name, line} <- lines,
        do: assert(Enum.map(line, & &1.number) == Enum.to_list(1..length(line)), message)

    for id <- 1..@forks do
      name = Shifu.Forked.name(context, id)
      assert {:ok, "done: " <> _text} = Shifu.Forked.outcome(context, id), message

      told =
        for %{type: :input_received, data: %{input_id: {:shifu_fork, ^name}}} <- entries, do: id

      assert told == [id], message
    end

    # Each call of each line ends once.
    for {_name, line} <- lines do
      requested = for %{type: :call_requested} = entry <- line, do: Entry.position(entry)
      finished = for %{type: :call_finished, data: data} <- line, do: data.call_id
      assert finished == Enum.uniq(finished), message
      assert requested -- finished == [], message
    end

    inputs =
      for %{type: :input_received, line: "main", data: data} <- entries, do: data.input_id

    assert Enum.sort(inputs) == Enum.to_list(1..@forks), message
  end

  # The supervisor of the Session gives up after more than 3 restarts in 5 seconds, of the
  # agent and the writer together, and that of a line after more than 10. A plugin is
  # started again up to 5 times in a row.
  defp kill_at_random(context, kills) do
    [:agent, :agent, :tape_writer, :branch, :branch, :branch, :plugin, :plugin]
    |> Enum.shuffle()
    |> Enum.take(kills)
    |> Enum.each(fn part ->
      Process.sleep(:rand.uniform(15) - 1)
      pid = await(fn -> part(context, part) end)
      Process.exit(pid, :kill)
      await(fn -> part(context, part) != pid end)
    end)
  end

  defp part(context, :plugin), do: plugin(context, Shifu.Toolbox)
  defp part(context, part), do: Names.whereis({part, context.id})

  defp send_until(_context, session, id, seed),
    do: retry(seed, "input #{id}", fn -> send_and_wait(session, id, "go") end)

  # Back to anywhere on the line so far, or to an empty start.
  defp rewind_until(session, id, seed) do
    {"main", number} = await_position(session)
    rewind_until(session, id, {"main", :rand.uniform(number + 1) - 1}, seed, 400)
  end

  defp await_position(session) do
    await(fn ->
      case Shifu.status(session) do
        %{position: position} -> position
        _restarting -> nil
      end
    end)
  end

  # Busy as long as the Run of the input goes on, and whatever is killed, it is
  # sent again under the same ID.
  defp rewind_until(session, id, position, seed, left) do
    assert left > 0, "seed #{seed}: rewind #{id} is never written"

    case Shifu.rewind(session, id, position) do
      :ok ->
        :ok

      {:error, _reason} ->
        Process.sleep(5)
        rewind_until(session, id, position, seed, left - 1)
    end
  end

  # Between two Runs there is none for a moment, so it has to be none at rest, too.
  defp settle(context, session, seed) do
    settled =
      Enum.find_value(1..2_000, fn _try ->
        with %{state: :ready, run: nil} <- Shifu.status(session),
             _state = rest(context),
             %{state: :ready, run: nil} = status <- Shifu.status(session) do
          status
        else
          # The request went with the plugin that ran it, which is an outcome. So the
          # application has the model asked again.
          %{wait: :model_failed, position: position} ->
            _reply = Shifu.append(session, {:again, position}, DefaultLoop.retry_model())
            nil

          _busy ->
            Process.sleep(5) != :ok
        end
      end)

    settled ||
      flunk("seed #{seed}: never ready without a Run\n#{diagnosis(context, session)}")
  end

  # What a Session that is stuck has to say for itself, so that one failure is
  # enough to find out why.
  defp diagnosis(context, session) do
    parts =
      for part <- [:agent, :branch, :plugins, :tape_writer], into: %{} do
        pid = Names.whereis({part, context.id})
        {part, pid && {Process.info(pid, [:message_queue_len, :current_stacktrace]), look(pid)}}
      end

    inspect(
      %{
        status: Shifu.status(session),
        tape: Enum.map(all_entries(context), &{Entry.position(&1), &1.type, &1.data}),
        parts: parts
      },
      limit: :infinity,
      pretty: true
    )
  end

  defp look(pid) do
    :sys.get_state(pid, 100)
  catch
    :exit, _reason -> :no_answer
  end

  defp check(context, status, runs, seed) do
    # Without forks this is the main line, with the list of plugins.
    entries = all_entries(context)
    message = "seed #{seed}: #{inspect(Enum.map(entries, &{Entry.position(&1), &1.type}))}"

    assert Enum.map(entries, &Entry.position/1) == for(n <- 1..length(entries), do: {"main", n}),
           message

    # Once per call, or a rewind would have run one again.
    assert runs == Enum.uniq(runs), message

    inputs = for %{type: :input_received, data: data} <- entries, do: data.input_id
    assert Enum.sort(inputs) == Enum.to_list(1..@inputs), message

    rewinds = for %{type: :thread_rewound, data: data} <- entries, do: data.rewind_id
    assert rewinds == Enum.uniq(rewinds), message

    # A rewind is there as a whole or not at all: each path ends with all calls of
    # it finished once.
    path = path(entries)
    requested = for %{type: :call_requested} = entry <- path, do: Entry.position(entry)
    finished = for %{type: :call_finished, data: data} <- path, do: data.call_id
    assert Enum.sort(finished) == requested, message

    on_path = MapSet.new(path, & &1.number)

    replayed =
      Enum.reduce(entries, Shifu.Session.new(context.id), fn entry, session ->
        if entry.number in on_path,
          do: session |> Shifu.Session.record(entry) |> Shifu.Session.prune(entry),
          else: Shifu.Session.skip(session, entry)
      end)

    assert status.position == {"main", replayed.number}, message
    assert status.run == replayed.run, message
    assert status.assigns == replayed.assigns, message

    assert status.calls == Map.filter(replayed.calls, fn {_id, c} -> c.outcome == nil end),
           message
  end

  # The entries of the one line that count, found by going back from the last.
  defp path(entries) do
    by_number = Map.new(entries, &{&1.number, &1})
    back(by_number, length(entries), [])
  end

  defp back(_entries, 0, path), do: path

  defp back(entries, number, path) do
    case entries[number] do
      %{type: :thread_rewound, data: %{from: {"main", from}}} = entry ->
        back(entries, from, [entry | path])

      entry ->
        back(entries, number - 1, [entry | path])
    end
  end
end
