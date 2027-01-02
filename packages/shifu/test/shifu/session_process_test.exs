defmodule Shifu.SessionProcessTest do
  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog
  import Shifu.Plugin, only: [custom: 2, custom: 3]

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Subscribers
  alias Shifu.PluginCrash
  alias Shifu.Tape
  alias Shifu.Whisper

  defmodule First do
    use Shifu.Scripted
  end

  defmodule Second do
    use Shifu.Scripted
  end

  defmodule Third do
    use Shifu.Scripted
  end

  # Has nothing to do in a Run, so that ends as soon as it opens.
  defmodule Passes do
    use Shifu.Plugin

    def propose(_session), do: :pass
  end

  defmodule Echo do
    use Shifu.Plugin

    def init(thread, opts),
      do: %{children: [{Elixir.Agent, fn -> {thread, opts} end}]}
  end

  defmodule NoStart do
    use Shifu.Plugin

    def init(_thread, _opts), do: raise("no processes today")
  end

  describe "starting" do
    test "needs a valid configuration", context do
      assert {:error, {:no_callbacks, Tape}} =
               Shifu.start_session(id: context.id, tape: context.storage, plugins: [Tape])

      assert {:error, %PluginCrash{plugin: NoStart, callback: :init}} =
               Shifu.start_session(id: context.id, tape: context.storage, plugins: [NoStart])
    end

    test "warns if no plugin ever proposes anything", context do
      warning = "Session #{context.id} has a propose/1"
      assert capture_log(fn -> start(context) end) =~ warning
      other = %{context | id: context.id <> " 2"}

      refute capture_log(fn -> start(other, plugins: [Passes]) end) =~
               "#{other.id} has a propose/1"
    end

    test "a Session that is running already is an error", context do
      session = start(context)
      assert session == context.id

      assert {:error, {:already_started, _pid}} =
               Shifu.start_session(id: context.id, tape: context.storage)
    end

    test "under a supervisor of the application", context do
      start_supervised!({Shifu, id: context.id, tape: context.storage})
      assert send_and_wait(Shifu.thread(context.id), "m1", "hi") == :ok
      stop_supervised!({Shifu, context.id})
      assert Shifu.close_session(context.id) == {:error, :not_found}
    end

    test "again by the supervisor of the application, once it is given up", context do
      start_supervised!({Shifu, id: context.id, tape: context.storage})
      session = context.id
      assert send_and_wait(session, "m1", "hi") == :ok
      await(fn -> List.last(types(context)) == :run_finished end)
      tree = Names.whereis({:session, context.id})
      monitor = Process.monitor(tree)

      # What happens when its processes crash too often.
      Supervisor.stop(tree, :shutdown)
      assert_receive {:DOWN, ^monitor, :process, ^tree, :shutdown}

      await(fn -> match?(%{state: :ready, position: {"main", 4}}, Shifu.status(session)) end)
      assert Names.whereis({:session, context.id}) not in [nil, tree]
      assert send_and_wait(session, "m2", "hi") == :ok
    end

    test "again goes on where the Tape ends", context do
      session = start(context, run: :stays_open)
      assert send_and_wait(session, "m1", "hi") == :ok
      assert Shifu.close_session(context.id) == :ok

      assert {:error, {:no_reply, _reason}} = send_and_wait(session, "m2", "hi")

      assert %{state: :ready, position: {"main", 5}} =
               status = Shifu.status(start(context, run: :stays_open))

      assert %{id: {"main", 2}} = status.run
    end
  end

  describe "sending" do
    test "answers once the entry is written, and writes it once", context do
      session = start(context, run: :stays_open)

      assert send_and_wait(session, "m1", "hi") == :ok
      assert send_and_wait(session, "m1", "hi") == :ok
      assert Shifu.append(session, "m1", custom("paused", nil)) == :ok

      assert {:ok, %{"main" => [_list, _run, input, custom]}} = Tape.read(context.tape)
      assert %Entry{number: 3, data: %{input_id: "m1", content: "hi"}} = input
      assert %Entry{number: 4, data: %{entry_id: "m1", by: :app, name: "paused"}} = custom
    end

    test "tells the sender why a plugin refused", context do
      deny = [check_entry: fn _session, _entry -> {:deny, :closed} end]
      session = start(context, plugins: [{First, deny}])

      assert send_and_wait(session, "m1", "hi") == {:rejected, :closed}
      assert types(context) == []
    end

    test "can be tried again after a plugin broke", context do
      broken = start_supervised!({Agent, fn -> true end})

      flaky = fn _session, _entry ->
        if Agent.get(broken, & &1), do: raise("oops"), else: :ok
      end

      session = start(context, plugins: [{First, on_crash: :fail_run, check_entry: flaky}])

      {:ok, input} = Shifu.push(session, {:user, "hi"}, id: "m1")
      more_tries(context)
      assert {:error, %PluginCrash{plugin: First}} = Shifu.await_reply(input)
      Agent.update(broken, &not/1)
      assert send_and_wait(session, "m1", "hi") == :ok
    end
  end

  describe "a mistake in the kernel" do
    test "is logged without the Session, the options of plugins and the message", context do
      # The list of plugins, the first entry, has no content.
      keep = &Shifu.Plugin.assign(&1, :last, &2.data[:content])
      plugins = [{First, apply_entry: keep, key: "whisper option"}]
      session = start(context, plugins: plugins)
      assert send_and_wait(session, "m1", "whisper input") == :ok
      _state = rest(context)

      log =
        capture_log(fn ->
          # No clause takes that, and the stacktrace shows the arguments.
          {{:shifu_kernel, {:function_clause, stacktrace}}, _call} =
            catch_exit(GenServer.call(Shifu.thread(session), {:unknown, "whisper result"}))

          refute inspect(stacktrace, limit: :infinity) =~ "whisper"
          await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
        end)

      assert log =~ "Shifu.Kernel.Job.request/2"
      assert log =~ "Last message"
      assert log =~ "number: 4"
      refute log =~ "whisper"
    end

    test "such as a message that nobody handles, isn't passed over", context do
      session = start(context, plugins: [{First, key: "whisper option"}])

      for name <- [{:thread, context.id}, {:plugin, context.id, First}] do
        old = Names.whereis(name)

        log =
          capture_log(fn ->
            GenServer.cast(old, {:unknown, "whisper message"})
            await(fn -> Names.whereis(name) not in [nil, old] end)
            await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
          end)

        assert log =~ "bad cast"
        refute log =~ "whisper"
      end

      assert send_and_wait(session, "m1", "hi") == :ok
    end

    test "can be looked for without them, also while the Tape can't be read", context do
      session = start(context, plugins: [{First, key: "secret option"}])
      _state = rest(context)
      assert inspect(:sys.get_status(thread(context))) =~ "number: 1"

      for _try <- 1..20, do: FaultyTape.break(context.faults, :read, :error)
      FaultyTape.break(context.faults, :append, :error)
      assert {:error, _reason} = send_and_wait(session, "m1", "hi")
      await(fn -> match?(%{state: :storage_down}, Shifu.status(session)) end)

      status = inspect(:sys.get_status(thread(context)), limit: :infinity)
      assert status =~ "number: 1"
      refute status =~ "secret"
    end
  end

  describe "what to do next" do
    test "is asked after every entry", context do
      session = start(context, plugins: [Passes])
      assert Shifu.subscribe(session) == :ok
      assert send_and_wait(session, "m1", "hi") == :ok

      id = context.id
      assert_receive {:shifu, ^id, {:entry, %Entry{number: 3, type: :input_received}}}
      assert_receive {:shifu, ^id, {:entry, %Entry{number: 4, type: :run_finished}}}
      assert %{run: nil, wait: nil, held: []} = Shifu.status(session)
    end

    test "comes after what has already arrived", context do
      session = start(context, plugins: [Passes])
      suspend(context)
      tasks = for id <- 1..3, do: Task.async(fn -> send_and_wait(session, id, "hi") end)

      await(fn ->
        match?(
          {:messages, [_first, _second, _third | _rest]},
          Process.info(thread(context), :messages)
        )
      end)

      :sys.resume(thread(context))

      assert Task.await_many(tasks) == [:ok, :ok, :ok]
      await(fn -> match?(%{run: nil, queue: 0}, Shifu.status(session)) end)
      # The first one opens a Run, and the others wait for the next one.
      run = &Enum.concat([[:run_started], List.duplicate(:input_received, &1), [:run_finished]])
      assert types(context) == run.(1) ++ run.(2)
    end

    test "is asked again after the time a plugin gave, or when the application says so",
         context do
      test = self()

      step = fn state ->
        send(test, {:asked, state.number})
        if state.number == 1, do: {:wait, :backoff, after: 20}, else: {:wait, :never}
      end

      session = start(context, run: :stays_open, plugins: [{First, propose: step}])
      assert_receive {:asked, 1}
      assert_receive {:asked, 1}
      # The test hears of it before the thread has the answer.
      await(fn -> match?(%{wait: :backoff}, Shifu.status(session)) end)

      assert send_and_wait(session, "m1", "hi") == :ok
      assert_receive {:asked, 3}
      refute_receive {:asked, 3}, 50
      assert Shifu.ask_again(session) == :ok
      assert_receive {:asked, 3}
      await(fn -> match?(%{wait: :never}, Shifu.status(session)) end)
    end

    test "is not asked for ever", context do
      endless = [propose: fn _session -> {:ok, [custom("again", nil)]} end]
      session = start(context, plugins: [{First, endless}])
      await(fn -> match?(%{wait: {:too_many_steps, 100}}, Shifu.status(session)) end)
      assert %{position: {"main", 101}} = Shifu.status(session)
      assert Shifu.subscribe(session) == :ok
      id = context.id

      # Refused messages don't write anything, and so don't start it again.
      _state = rest(context)
      assert length(types(context)) == 100
      assert Shifu.ask_again(session) == :ok
      # That is another hundred groups.
      assert_receive {:shifu, ^id, {:notice, {:too_many_steps, 100}}}, 2_000
      assert length(types(context)) == 200
    end

    test "is asked as often as the application allows", context do
      count = fn state ->
        if state.number < 251, do: {:ok, [custom("more", 1)]}, else: :pass
      end

      for {max, written, wait} <- [
            {3, 4, {:too_many_steps, 3}},
            {250, 251, {:too_many_steps, 250}},
            {251, 251, nil},
            {:infinity, 251, nil}
          ] do
        context = %{context | id: "#{context.id} #{max}"}
        session = start(context, plugins: [{First, propose: count}], max_proposals: max)

        await(fn ->
          status = Shifu.status(session)
          status.position == {"main", written} and status.wait == wait
        end)
      end
    end

    test "can be stopped even if nothing limits it", context do
      endless = fn
        %{run: nil} -> :pass
        _session -> {:ok, [custom("again", nil)]}
      end

      session = start(context, plugins: [{First, propose: endless}], max_proposals: :infinity)
      :ok = send_and_wait(session, "m1", "hi")

      await(fn ->
        {"main", number} = Shifu.status(session).position
        number > 150
      end)

      assert Shifu.stop(session, "s1", :run) == :ok
      await(fn -> List.last(types(context)) == :run_finished end)
    end

    test "has neither its answer nor the fields of its exception in the log", context do
      whisper = "whisper of a plugin"

      for {step, said} <- [
            {fn _session -> {:ok, whisper} end, ":invalid_answer"},
            {fn _session -> raise Whisper, seen: whisper end, "it broke"},
            # As from a call to a process of its own that raises.
            {fn _session ->
               exit({{%Whisper{seen: whisper}, []}, {GenServer, :call, [self(), whisper, 5_000]}})
             end, "exited in GenServer.call/3: ** (#{inspect(Whisper)}) it broke"},
            {fn _session -> throw({:bad, whisper}) end, "** (throw) {:bad, ...}"}
          ] do
        context = %{context | id: "#{context.id} #{said}"}

        log =
          capture_log(fn ->
            session = start(context, plugins: [])
            :ok = Shifu.subscribe(session)
            :ok = Shifu.add_plugin(session, Shifu.Held.name({First, propose: step}))
            assert_receive {:shifu, _id, {:notice, {:plugin_crashed, _crash}}}
            :ok = Shifu.close_session(session)
          end)

        assert log =~ said
        refute log =~ whisper
      end
    end

    test "is not asked at all if the limit makes no sense", context do
      for max <- [0, "100", nil] do
        options = [id: context.id, tape: context.storage, max_proposals: max]
        assert Shifu.start_session(options) == {:error, {:invalid_option, :max_proposals}}
      end
    end

    test "needs options that make sense", context do
      for {option, wrong} <- [
            id: :a,
            tape: "whisper",
            plugins: Toolbox,
            tools: [],
            forks: [],
            snapshot_every: 0
          ] do
        options = Keyword.merge([id: context.id, tape: context.storage], [{option, wrong}])
        assert Shifu.start_session(options) == {:error, {:invalid_option, option}}
      end
    end

    test "names an option that is missing, repeated or unknown, and shows no value" do
      for {options, said} <- [
            {[id: "whisper"], ~r/^required :tape option/},
            {[tape: Tape.Memory], ~r/^required :id option/},
            {[id: "a", id: "whisper"], ~r/^unknown or repeated options \[:id\]$/},
            {[plugin: "whisper"], ~r/^unknown or repeated options \[:plugin\]$/}
          ],
          do: assert_raise(ArgumentError, said, fn -> Shifu.start_session(options) end)
    end

    test "rejects invalid plugin restart delays and leftover timeouts", context do
      for option <- [:plugin_restart_delay, :leftover_timeout], value <- [-1, "200", nil] do
        options = [{option, value}, id: context.id, tape: context.storage]
        assert Shifu.start_session(options) == {:error, {:invalid_option, option}}
      end
    end

    test "shows the calls that a plugin holds", context do
      hold = [check_entry: fn _session, _entry -> {:hold, :approval} end]
      call = Shifu.Plugin.call("deploy", %{to: "prod"})

      session =
        start(context,
          plugins: [{First, [propose: fn _session -> {:ok, [call]} end] ++ hold}],
          toolbox: %{"deploy" => [run: fn _args, _context -> {:ok, nil} end]}
        )

      await(fn -> Shifu.status(session).held != [] end)

      assert [%{plugin: First, reason: :approval, entry: entry}] = Shifu.status(session).held
      assert %{tool: "deploy", args: %{to: "prod"}} = entry.data
    end
  end

  test "what the application says about an input and a stop is written with them", context do
    trim = fn _session, entry -> update_in(entry.data.meta, &Map.delete(&1, :token)) end
    remember = fn state, entry -> put_in(state.assigns[entry.type], entry.data.meta) end

    session =
      start(context,
        run: :stays_open,
        plugins: [{First, prepare_entry: trim, apply_entry: remember}]
      )

    :ok = send_and_wait(session, "m1", "hi", %{channel: "C1", token: "sk-1"})
    # The ID alone says that it is the same.
    :ok = send_and_wait(session, "m1", "hi", %{channel: "C2"})
    :ok = Shifu.stop(session, "s1", :run, %{user: "U7"})
    await(fn -> length(types(context)) == 4 end)

    metas = for entry <- entries(context), do: {entry.type, entry.data.meta}

    assert metas == [
             run_started: %{},
             input_received: %{channel: "C1"},
             stop_requested: %{user: "U7"},
             run_finished: %{}
           ]

    # Plugins see what the kernel wrote in the group after that.
    _state = rest(context)
    # The list of plugins has no metadata.
    assert Shifu.status(session).assigns == Map.new([{:plugins_changed, %{}} | metas])
  end

  test "a stop ends the Run, and does no harm twice", context do
    session = start(context, run: :stays_open)
    :ok = send_and_wait(session, "m1", "hi")
    assert Shifu.stop(session, "s1", :run) == :ok

    await(fn ->
      types(context) == [:run_started, :input_received, :stop_requested, :run_finished]
    end)

    assert Shifu.stop(session, "s1", :run) == :ok
    assert length(entries(context)) == 4
    assert %{run: nil} = Shifu.status(session)
  end

  describe "a subscriber" do
    test "gets every entry once, after those it has", context do
      session = start(context, run: :stays_open)
      for id <- 1..3, do: assert(say_inside(session, id, "hi") == :ok)

      assert Shifu.subscribe(session, %{"main" => 3}) == :ok
      assert say_inside(session, 4, "hi") == :ok

      numbers =
        for _time <- 1..3 do
          assert_receive {:shifu, _id, {:entry, entry}}
          entry.number
        end

      assert numbers == [4, 5, 6]
      refute_received {:shifu, _id, {:entry, _entry}}
    end

    test "can ask for entries that are not there yet", context do
      session = start(context, run: :stays_open)
      assert Shifu.subscribe(session, %{"main" => 4}) == :ok
      for id <- 1..3, do: assert(say_inside(session, id, "hi") == :ok)

      assert_receive {:shifu, _id, {:entry, %Entry{number: 5}}}
      refute_received {:shifu, _id, {:entry, _entry}}
    end

    test "has to say what it has with a number for each line", context do
      session = start(context)

      for seen <- [
            %{"main" => -1},
            %{"main" => nil},
            %{"main" => "3"},
            %{main: 3},
            %{"main" => 1, {"main", 2} => 3}
          ] do
        assert_raise ArgumentError, ~r/the last number that is known of each line/, fn ->
          Shifu.subscribe(session, seen)
        end
      end

      # None of them is one.
      assert :sys.get_state(thread(context)).runtime.news.subscribers.seen == %{}
      assert Shifu.subscribe(session, %{"main" => 0, "7" => 3}) == :ok
    end

    test "that is gone is forgotten", context do
      session = start(context)
      task = Task.async(fn -> Shifu.subscribe(session) end)
      assert Task.await(task) == :ok

      await(fn ->
        %Subscribers{seen: seen} = :sys.get_state(thread(context)).runtime.news.subscribers
        seen == %{}
      end)
    end

    test "is told when a plugin breaks, and the log says where", context do
      break = [propose: fn _session -> raise "oops" end]

      log =
        capture_log(fn ->
          session = start(context, plugins: [{First, break}])
          assert Shifu.subscribe(session) == :ok
          assert Shifu.ask_again(session) == :ok

          assert_receive {:shifu, _id, {:notice, {:plugin_crashed, %PluginCrash{} = crash}}}
          assert crash.plugin == First
          assert [%PluginCrash{plugin: First}] = Shifu.status(session).broken
        end)

      assert log =~ "SessionProcessTest.First.propose broke"
      assert log =~ "session_process_test.exs"
    end

    test "is told once if a plugin changes what is the kernel's, and it has no effect", context do
      meddle = fn state, entry ->
        if entry.number < 4,
          do: %{state | run: :mine},
          else: %{state | calls: %{}, run: nil}
      end

      add = fn state, _entry -> %{state | assigns: %{added: state.number}, tools: nil} end
      fine = fn state, entry -> put_in(state.private[:last], entry.number) end

      plugins = [
        {First, apply_entry: meddle},
        {Second, apply_entry: add},
        {Third, apply_entry: fine}
      ]

      session = start(context, run: :stays_open, plugins: plugins)
      assert Shifu.subscribe(session) == :ok

      for id <- 1..4, do: assert(say_inside(session, id, "hi") == :ok)
      assert %{run: %{id: {"main", 2}}, assigns: %{added: 6}} = Shifu.status(session)

      assert_receive {:shifu, _id, {:notice, {:ignored_change, First, [:run]}}}
      assert_receive {:shifu, _id, {:notice, {:ignored_change, Second, [:tools]}}}
      refute_received {:shifu, _id, {:notice, _notice}}

      # Not for what was there before.
      :ok = Shifu.close_session(context.id)

      log =
        capture_log(fn ->
          session = start_again(context, run: :stays_open, plugins: plugins)
          await(fn -> match?(%{behind: 0}, Shifu.status(session)) end)
        end)

      refute log =~ "{:ignored_change, Shifu.SessionProcessTest.First"
    end

    test "is told which of several with the same module broke", context do
      # The first input breaks the one, and leaves the other alone.
      break = fn state, entry ->
        if entry.type == :plugins_changed, do: state, else: raise("oops")
      end

      count = fn state, _entry -> update_in(state.private[:count], &((&1 || 0) + 1)) end

      plugins = [
        {First, apply_entry: count},
        {First, as: :docs, on_crash: :skip, apply_entry: break}
      ]

      log =
        capture_log(fn ->
          session = start(context, run: :stays_open, plugins: plugins)
          assert Shifu.subscribe(session) == :ok

          {:ok, input} = Shifu.push(session, {:user, "hi"}, id: "m1")
          more_tries(context)
          assert Shifu.await_reply(input) == :ok

          for _try <- 1..6 do
            assert_receive {:shifu, _id, {:notice, {:plugin_crashed, %PluginCrash{} = crash}}}
            assert crash.plugin == {First, :docs}
          end

          assert_receive {:shifu, _id, {:notice, {:plugin_failed, {First, :docs}}}}
          assert [%PluginCrash{plugin: {First, :docs}}] = Shifu.status(session).broken
          assert say_inside(session, "m2", "hi") == :ok
          refute_received {:shifu, _id, {:notice, _notice}}
        end)

      assert log =~ "{Shifu.SessionProcessTest.First, :docs}.apply_entry broke"
    end

    test "is told of a proposal that isn't allowed, and the log says less", context do
      wrong = Entry.call_deferred({"main", 7}, %{note: "hunter2"})

      log =
        capture_log(fn ->
          session = start(context, plugins: [{First, propose: fn _session -> {:ok, [wrong]} end}])
          assert Shifu.subscribe(session) == :ok
          assert Shifu.ask_again(session) == :ok

          assert_receive {:shifu, _id, {:notice, notice}}
          assert notice == {:invalid_proposal, First, :not_open, wrong}

          # Nothing is held up by that.
          assert Shifu.status(session).broken == []
          assert send_and_wait(session, "m1", "hi") == :ok
        end)

      assert log =~ "{:invalid_proposal, Shifu.SessionProcessTest.First, :not_open}"
      refute log =~ "hunter2"
    end
  end

  describe "a storage" do
    test "that fails has the Session computed again, and the sender try again", context do
      for {fault, id} <- [error: 1, exit: 2, lost_answer: 3] do
        session = if id == 1, do: start(context, run: :stays_open), else: Shifu.thread(context.id)
        FaultyTape.break(context.faults, :append, fault)

        assert {:error, _reason} = say_inside(session, id, "hi")
        await(fn -> Shifu.status(session).state == :ready end)
        assert say_inside(session, id, "hi") == :ok
      end

      assert {:ok, %{"main" => [_list | entries]}} = Tape.read(context.tape)
      assert Enum.map(without_runs(entries), & &1.data.input_id) == [1, 2, 3]
    end

    test "that somebody else writes to is read again", context do
      session = start(context, run: :stays_open)

      other = Entry.put_position(custom("other", nil), {"main", 2}, DateTime.utc_now())

      write = fn id, line, expected, _entries, opts ->
        FaultyTape.append(id, line, expected, [other], opts)
      end

      FaultyTape.break(context.faults, :append, write)
      assert send_and_wait(session, "m1", "hi") == {:error, :conflict}
      await(fn -> Shifu.status(session).state == :ready end)
      assert send_and_wait(session, "m1", "hi") == :ok
      assert without_runs(types(context)) == [:custom_recorded, :input_received]
    end

    test "that is down for a while doesn't end the Session", context do
      # The first read is for the list of plugins, without which there is no start.
      FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)
      for _time <- 1..4, do: FaultyTape.break(context.faults, :read, :error)

      session = start(context)
      pid = thread(context)
      assert Shifu.subscribe(session) == :ok
      await(fn -> match?(%{state: :storage_down}, Shifu.status(session)) end)
      assert send_and_wait(session, "m1", "hi") == {:error, :storage_down}
      # Left over from before the storage failed.
      send(thread(context), :advance)

      await(fn -> send_and_wait(session, "m1", "hi") == :ok end)
      assert thread(context) == pid
      assert_receive {:shifu, _id, {:entry, %Entry{number: 2}}}
    end

    test "with an entry of a newer Shifu isn't used, and nothing is written", context do
      input = Entry.input_received("m1", "hi")
      newer = Entry.put_position(%{input | version: 3}, {"main", 1}, DateTime.utc_now())
      # Past the check in Shifu.Tape, as the newer one would. It is there once the list
      # of plugins has been read: on a Tape that has it already, nothing starts.
      write = fn ->
        :ok = Tape.Memory.append(context.id, "main", 0, [newer], memory_options(context))
      end

      FaultyTape.break(context.faults, :read, {:after, write})

      log =
        capture_log(fn ->
          session = start(context)
          assert %{state: :storage_down} = Shifu.status(session)
          assert send_and_wait(session, "m2", "hi") == {:error, :storage_down}
        end)

      assert log =~ "can't read the Tape"
      assert log =~ ~s({:unknown_version, {"main", 1}, 3})
      assert entries(context) == [newer]
    end

    test "that loses the answer still gets the entry to the subscribers", context do
      session = start(context, run: :stays_open)
      assert Shifu.subscribe(session) == :ok
      assert_receive {:shifu, _id, {:entry, %Entry{type: :plugins_changed}}}
      FaultyTape.break(context.faults, :append, :lost_answer)
      FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)
      FaultyTape.break(context.faults, :read, :error)

      assert {:error, {:exit, :timeout}} = send_and_wait(session, "m1", "hi")
      assert_receive {:shifu, _id, {:entry, %Entry{number: 2}}}
      assert_receive {:shifu, _id, {:entry, %Entry{number: 3}}}
      refute_receive {:shifu, _id, {:entry, _entry}}, 20
    end

    test "that fails on what a plugin proposes gets it again", context do
      session = start(context, plugins: [Passes])

      FaultyTape.break(context.faults, :append, fn _id, _line, _expected, _entries, _opts ->
        :ok
      end)

      FaultyTape.break(context.faults, :append, :error)

      assert send_and_wait(session, "m1", "hi") == :ok
      await(fn -> types(context) == [:run_started, :input_received, :run_finished] end)
    end

    test "gets a snapshot now and then, and can do without", context do
      session = start(context, run: :stays_open, snapshot_every: 4)

      assert send_and_wait(session, 1, "hi") == :ok
      assert Tape.load_snapshot(context.tape, "main") == {:ok, nil}
      assert say_inside(session, 2, "hi") == :ok
      # A snapshot is saved without the sender waiting for it.
      _state = rest(context)
      assert {:ok, %{number: 4, session: %{number: 4}}} = Tape.load_snapshot(context.tape, "main")

      FaultyTape.break(context.faults, :save_snapshot, :error)
      assert say_inside(session, 3, "hi") == :ok
      assert say_inside(session, 4, "hi") == :ok
      assert say_inside(session, 5, "hi") == :ok
      _state = rest(context)
      assert {:ok, %{number: 4, session: %{number: 4}}} = Tape.load_snapshot(context.tape, "main")

      crash(context)
      assert %{position: {"main", 8}} = Shifu.status(session)
    end
  end

  describe "a crash of the thread" do
    test "after any entry leads to the same Session", context do
      count = [
        apply_entry: fn state, entry ->
          Shifu.Plugin.assign(state, :seen, [entry.data | state.assigns[:seen] || []])
        end
      ]

      session = start(context, plugins: [{First, count}, Passes])

      for {id, number} <- [{"m1", 4}, {"m2", 7}] do
        assert send_and_wait(session, id, "hi") == :ok
        await(fn -> Shifu.status(session).position == {"main", number} end)
        before = Shifu.status(session)
        crash(context)
        await(fn -> Shifu.status(session) == before end)
      end
    end

    test "in between is made up for", context do
      session = start(context, plugins: [Passes])
      # The input is written, but the thread is gone before it goes on.
      FaultyTape.break(context.faults, :append, fn id, line, expected, entries, opts ->
        FaultyTape.append(id, line, expected, entries, opts)
        die(:thread)
        exit(:gone)
      end)

      assert {:error, {:no_reply, _reason}} = send_and_wait(session, "m1", "hi")

      await(fn ->
        types(context) == [:run_started, :input_received, :run_restarted, :run_finished]
      end)

      assert send_and_wait(session, "m1", "hi") == :ok
      assert length(types(context)) == 4
    end
  end

  describe "a Session without messages" do
    test "doesn't keep in memory what earlier ones left there", context do
      plugins = Shifu.Held.name([{First, propose: fn _session -> :pass end}])
      {:ok, given} = PluginList.given(plugins: plugins)

      options = [
        id: context.id,
        tape: context.tape,
        snapshot_every: 100,
        max_proposals: 100,
        max_run_restarts: 5,
        leftover_timeout: 5_000,
        worked: :atomics.new(1, [])
      ]

      start_supervised!({Task.Supervisor, name: Names.via({:workers, context.id})})
      thread = [hibernate_after: 50, line: "main", given: fn -> given end] ++ options
      pid = start_supervised!({Shifu.Kernel.Thread, thread})
      start_supervised!({Shifu.Kernel.Plugins, context.id})
      session = context.id

      memory = fn -> pid |> Process.info(:memory) |> elem(1) end

      busy =
        for n <- 1..200 do
          :ok = send_and_wait(session, n, Enum.to_list(1..1_000))
          memory.()
        end

      # It gets no message, so nothing else would have it collect its garbage.
      await(fn -> memory.() < Enum.max(busy) / 2 end)
      # The list, and three entries for each Run.
      await(fn -> match?(%{position: {"main", 601}}, Shifu.status(session)) end)
    end
  end

  describe "the processes of a plugin" do
    defp child(context) do
      with pid when pid != nil <- Names.whereis({:plugin_children, context.id, Echo}),
           [{_id, child, _type, _modules}] when is_pid(child) <- Supervisor.which_children(pid),
           do: child
    catch
      :exit, _gone -> nil
    end

    test "get the name of the line and the options", context do
      session = start(context, plugins: [First, {Echo, channel: "#dev"}])
      assert %{state: :ready} = Shifu.status(session)
      assert Agent.get(child(context), & &1) == {Shifu.thread(session), [channel: "#dev"]}
    end

    test "are there for each of several with the same module", context do
      session = start(context, plugins: [Echo, {Echo, as: :docs, channel: "#docs"}])
      assert %{state: :ready} = Shifu.status(session)

      for {plugin, opts} <- [{Echo, []}, {{Echo, :docs}, channel: "#docs"}] do
        supervisor = Names.whereis({:plugin_children, context.id, plugin})
        assert [{_id, child, _type, _modules}] = Supervisor.which_children(supervisor)
        assert Agent.get(child, & &1) == {Shifu.thread(session), opts}
      end

      assert Shifu.subscribe(session) == :ok
      Process.exit(Names.whereis({:plugin_children, context.id, {Echo, :docs}}), :kill)
      assert_receive {:shifu, _id, {:notice, {:plugin_processes_stopped, {Echo, :docs}}}}
      assert Names.whereis({:plugin_children, context.id, Echo})
    end

    test "are given up after too many crashes, and the Session goes on", context do
      session = start(context, plugins: [Echo])
      assert %{state: :ready} = Shifu.status(session)
      # The one that is running now also looks for them after a restart.
      crash(context)
      assert Shifu.subscribe(session) == :ok
      pid = thread(context)

      for _time <- 1..4 do
        with child when is_pid(child) <- child(context) do
          monitor = Process.monitor(child)
          Process.exit(child, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^child, _reason}
          await(fn -> child(context) != child end)
        end
      end

      assert_receive {:shifu, _id, {:notice, {:plugin_processes_stopped, Echo}}}
      assert thread(context) == pid
      assert send_and_wait(session, "m1", "hi") == :ok
    end
  end

  test "values for assigns in another version don't get to the Session", context do
    session = start(context)
    newer = %{Entry.assigns_changed(mode: :plan) | version: 3}

    assert_raise ArgumentError, ~r/:assigns_changed can't have another version/, fn ->
      Shifu.append(session, "a1", newer)
    end

    assert Shifu.append(session, "a1", %{newer | version: 2}) == :ok
  end

  test "a late answer to the thread is ignored", context do
    session = start(context)
    send(thread(context), {make_ref(), :ok})
    assert Shifu.append(session, "a1", custom("note", 1, version: 2)) == :ok
  end
end
