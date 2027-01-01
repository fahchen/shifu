defmodule Shifu.ForkPluginsTest do
  @moduledoc "Forks with a list of plugins of their own."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.FakeService
  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Held
  alias Shifu.Kernel.Names
  alias Shifu.Plugins.Secrets
  alias Shifu.Toolbox

  # A plugin with a process that holds its `:tag`, and a tool that says it.
  defmodule Tagged do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(thread, opts) do
      key = {__MODULE__, opts[:key]}
      name = Shifu.Plugin.name(thread, key)

      run = fn _args, context ->
        {:ok, Elixir.Agent.get(Shifu.Plugin.name(context.thread, key), & &1)}
      end

      tool = %Shifu.Tool{
        name: "tag_#{opts[:key]}",
        run: run,
        input_schema: %{},
        output_schema: %{}
      }

      args = [Function, :identity, [opts[:tag]], [name: name]]
      %{tools: [tool], children: [%{id: :tag, start: {Elixir.Agent, :start_link, args}}]}
    end
  end

  # Keeps what it has seen of inputs.
  defmodule Notes do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, _opts), do: %{private: %{seen: []}}

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :input_received, data: %{content: content}}),
      do: put_private(session, :seen, [content | session.private.seen])

    def apply_entry(session, _entry), do: session
  end

  defmodule Quiet do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, _opts), do: %{}
  end

  defmodule Step do
    @moduledoc false
    use Shifu.Scripted, only: [:apply_entry]
  end

  # Its `init` does what the process in `:ask` says.
  defmodule Asking do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, opts) do
      case GenServer.call(opts[:ask], :init, 10_000) do
        :ok -> %{}
        :fail -> :not_an_answer
      end
    end
  end

  defmodule Answers do
    @moduledoc false
    use GenServer

    @impl GenServer
    def init(test), do: {:ok, {test, :ok}}

    @impl GenServer
    def handle_call(:init, from, {test, :wait} = state) do
      send(test, {:init, from})
      {:noreply, state}
    end

    def handle_call(:init, _from, {_test, answer} = state), do: {:reply, answer, state}

    @impl GenServer
    def handle_cast(answer, {test, _earlier}), do: {:noreply, {test, answer}}
  end

  @token "made-up-token-of-main"
  @other "made-up-token-of-a-fork"

  def secret, do: {:ok, @token}
  def other_secret, do: {:ok, @other}

  setup do
    test = self()
    %{owner: test, toolbox: Forked.toolbox(test)}
  end

  # A list for a fork, with the loop and the tools that all of them need.
  defp list(context, plugins),
    do: Held.name(plugins ++ [DefaultLoop, {Toolbox, tools: context.toolbox}])

  defp open(context, opts \\ []) do
    {plugins, opts} = Keyword.pop(opts, :plugins, [])
    start(context, [plugins: plugins ++ Forked.plugins(), toolbox: context.toolbox] ++ opts)
  end

  defp running(context, session, id, opts \\ []) do
    :ok = fork_and_wait(session, "wait #{id}", [id: id] ++ opts)
    assert_receive {:waiting, ^id, tool, held}
    {tool, held, name(context, id)}
  end

  defp ids(data), do: Enum.map(data.plugins, &elem(&1, 0))

  defp configured(context, line),
    do: for(%{type: :plugins_changed, data: data} <- line(context, line), do: data)

  defp runtime(context, line),
    do: :sys.get_state(Names.whereis({:thread, Names.line(context.id, line)})).runtime

  defp private(context, line, plugin),
    do: runtime(context, line).kernel.session.private[plugin]

  defp processes(context, line, plugin),
    do: Names.whereis({:plugin_children, Names.line(context.id, line), plugin})

  # What a tool of `Tagged` answers on a line.
  defp tag(context, session, line, as, id) do
    :ok = push_and_wait(session, {:call, "tag_#{as}", %{}}, id: id, line: line)

    await(fn ->
      entries = line(context, line)
      source = {:app, id}

      with %{number: number} <- Enum.find(entries, &match?(%{data: %{source: ^source}}, &1)),
           call = {line, number},
           %{data: %{value: value}} <-
             Enum.find(entries, &match?(%{data: %{call_id: ^call, value: _value}}, &1)),
           do: value
    end)
  end

  test "a fork takes a named list or one of its own, and writes the list", context do
    research = list(context, [Notes])
    session = open(context, forks: %{"research" => [plugins: research]})

    {_tool, _held, first} = running(context, session, "a", config: "research")

    {_tool, _held, second} =
      running(context, session, "b", plugins: list(context, [{Tagged, as: :b, key: :b, tag: 2}]))

    assert [data] = configured(context, first)
    assert ids(data) == [Notes, DefaultLoop, Toolbox]
    assert [data] = configured(context, second)
    assert ids(data) == [Tagged, DefaultLoop, Toolbox]

    refute Enum.any?(tape(context), fn
             %{type: :call_requested, data: %{args: args}} -> is_map_key(args, :config)
             _other -> false
           end)

    # Sent again, it is the same one, whatever it names by now.
    assert fork_and_wait(session, "x", id: "a", config: "gone") == :ok
  end

  test "a fork with a list that can't be is refused, and nothing is written", context do
    session = open(context)
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> Shifu.status(session).run == nil end)
    rest(context)
    before = tape(context)

    assert fork_and_wait(session, "x", id: "a", config: "research") ==
             {:error, {:no_such_config, "research"}}

    assert fork_and_wait(session, "x", id: "a", plugins: [String]) ==
             {:error, {:no_callbacks, String}}

    assert {:error, {:unstorable_option, Notes, :pid}} =
             fork_and_wait(session, "x", id: "a", plugins: [{Notes, pid: self()}])

    assert_raise ArgumentError, ~r/:config or :plugins/, fn ->
      fork_and_wait(session, "x", id: "a", config: "research", plugins: [])
    end

    assert tape(context) == before
  end

  test "a change of the plugins on one line leaves the other as it was", context do
    session = open(context)
    {tool, _held, first} = running(context, session, "a")
    main = runtime(context, "main").kernel.config.plugins

    assert Shifu.add_plugin(session, Notes, line: first) == :ok
    :ok = Shifu.append(session, "n1", Shifu.Entry.custom_recorded("note", 1), line: first)
    assert runtime(context, "main").kernel.config.plugins == main
    assert private(context, "main", Notes) == nil
    assert private(context, first, Notes) != nil

    assert Shifu.add_plugin(session, {Tagged, as: :main, key: :main, tag: 1}) == :ok
    assert processes(context, first, {Tagged, :main}) == nil
    assert Shifu.status(session, line: first).plugins[{Tagged, :main}] == nil

    assert Shifu.add_plugin(session, {Tagged, as: :own, key: :own, tag: 2}, line: first) == :ok
    await(fn -> processes(context, first, {Tagged, :own}) end)
    assert Shifu.update_plugin(session, {Tagged, :own}, [key: :own, tag: 3], line: first) == :ok
    assert await(fn -> tag(context, session, first, :own, "t1") == 3 end)

    own = processes(context, first, {Tagged, :own})
    monitor = Process.monitor(own)
    assert Shifu.remove_plugin(session, {Tagged, :own}, line: first) == {:error, :busy}
    send(tool, {:say, "a"})
    await(fn -> outcome(context, "a") end)
    assert await(fn -> Shifu.remove_plugin(session, {Tagged, :own}, line: first) == :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^own, _reason}
    assert processes(context, "main", {Tagged, :main}) != nil
  end

  test "only a plugin that is another one gets processes of its own", context do
    one = {Tagged, as: :one, key: :one, tag: "main"}
    two = {Tagged, as: :two, key: :two, tag: "shared"}
    session = open(context, plugins: [one, two])
    await(fn -> processes(context, "main", {Tagged, :two}) end)

    own = list(context, [{Tagged, as: :one, key: :one, tag: "fork"}, two])
    {_tool, held, first} = running(context, session, "a", plugins: own)
    mine = await(fn -> processes(context, first, {Tagged, :one}) end)

    assert mine != processes(context, "main", {Tagged, :one})
    assert processes(context, first, {Tagged, :two}) == nil

    # Each finds its own, and the shared one where it has none.
    assert tag(context, session, first, :one, "t1") == "fork"
    assert tag(context, session, "main", :one, "t2") == "main"
    assert tag(context, session, first, :two, "t3") == "shared"
    assert held.thread != session
    assert {^first, _number} = Shifu.status(held.thread).position

    # What it shares stays as long as it is there, what it doesn't can change.
    assert Shifu.update_plugin(session, {Tagged, :two}, key: :two, tag: "new") == {:error, :busy}
    assert Shifu.remove_plugin(session, {Tagged, :two}) == {:error, :busy}
    assert Shifu.update_plugin(session, {Tagged, :one}, key: :one, tag: "newer") == :ok
    assert await(fn -> tag(context, session, "main", :one, "t4") == "newer" end)
    assert tag(context, session, first, :one, "t5") == "fork"

    # Nor once the fork has one of its own.
    assert Shifu.update_plugin(session, {Tagged, :two}, [key: :two, tag: "of a"], line: first) ==
             :ok

    assert await(fn ->
             Shifu.update_plugin(session, {Tagged, :two}, key: :two, tag: "new") == :ok
           end)

    assert tag(context, session, first, :two, "t6") == "of a"
  end

  test "a fork in a fork shares with the one it is from, and holds up its changes",
       context do
    session = open(context, plugins: [{Tagged, as: :main, key: :main, tag: "main"}])

    own =
      list(context, [
        {Tagged, as: :main, key: :main, tag: "main"},
        {Tagged, as: :own, key: :own, tag: "first"}
      ])

    {tool, _held, first} = running(context, session, "a", plugins: own)
    await(fn -> processes(context, first, {Tagged, :own}) end)

    :ok = fork_and_wait(session, "wait b", id: "b", line: first)
    assert_receive {:waiting, "b", inner, held}
    second = held.line
    assert second =~ "#{first}/"

    assert tag(context, session, second, :own, "t1") == "first"
    assert tag(context, session, second, :main, "t2") == "main"
    assert Shifu.remove_plugin(session, {Tagged, :own}, line: first) == {:error, :busy}
    assert Shifu.remove_plugin(session, {Tagged, :main}) == {:error, :busy}

    send(inner, {:say, "b"})
    send(tool, {:say, "a"})
    await(fn -> outcome(context, "a") end)
    assert await(fn -> Shifu.remove_plugin(session, {Tagged, :main}) == :ok end)
  end

  test "the state of a fork with another list is that of having had it from the start",
       context do
    session = open(context)
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> Shifu.status(session).run == nil end)
    rest(context)

    {_tool, _held, first} = running(context, session, "a", plugins: list(context, [Notes]))

    assert await(fn -> private(context, first, Notes) == %{seen: ["wait a", "hi"]} end)
    assert private(context, "main", Notes) == nil
  end

  test "a fork goes on with its own list after a restart", context do
    session = open(context)
    own = list(context, [{Tagged, as: :own, key: :own, tag: "kept"}])
    {_tool, _held, first} = running(context, session, "a", plugins: own)
    :ok = Shifu.close_session(context.id)

    session = open(context)
    assert_receive {:waiting, "a", _tool, held}
    assert held.line == first
    assert tag(context, session, first, :own, "t1") == "kept"
    assert processes(context, "main", {Tagged, :own}) == nil
  end

  test "a fork with plugins that don't work ends with that", context do
    answers =
      start_link_supervised!(%{id: Answers, start: {GenServer, :start_link, [Answers, self()]}})

    session = open(context)
    GenServer.cast(answers, :wait)

    :ok =
      fork_and_wait(session, "x", id: "a", plugins: list(context, [{Asking, ask: answers}]))

    assert_receive {:init, from}
    fork = Names.whereis({:thread, Names.line(context.id, name(context, "a"))})
    test = self()

    _state = rest(context)
    # The fork is ended once the main line has that, so until then its process goes on.
    FaultyTape.break(context.faults, :append, fn _id, "main", _expected, _entries, _opts ->
      send(test, {:writing, self()})
      receive(do: (:go_on -> :ok))
    end)

    GenServer.reply(from, :fail)
    assert_receive {:writing, writer}
    # It isn't tried again.
    assert %{line: "3", worked?: false, at: nil} = :sys.get_state(fork).plugins
    send(writer, :go_on)

    assert {:error, %Shifu.PluginCrash{}} = await(fn -> outcome(context, "a") end)
  end

  test "a fork that is on the Tape asks again until its plugins work", context do
    answers =
      start_link_supervised!(%{id: Answers, start: {GenServer, :start_link, [Answers, self()]}})

    session = open(context)
    own = list(context, [{Asking, ask: answers}])
    {_tool, _held, first} = running(context, session, "a", plugins: own)
    :ok = Shifu.close_session(context.id)

    GenServer.cast(answers, :fail)
    _session = open(context)

    fork = await(fn -> Names.whereis({:thread, Names.line(context.id, first)}) end)
    await(fn -> :sys.get_state(fork).plugins.tries != %{} end)
    refute outcome(context, "a")
    GenServer.cast(answers, :ok)

    assert_receive {:waiting, "a", tool, _held}, 500
    send(tool, {:say, "a"})
    assert await(fn -> outcome(context, "a") end) == {:ok, "a"}
  end

  test "a fork waits for a change of the line it is from", context do
    answers =
      start_link_supervised!(%{id: Answers, start: {GenServer, :start_link, [Answers, self()]}})

    session = open(context)
    GenServer.cast(answers, :wait)

    change = Task.async(fn -> Shifu.add_plugin(session, {Asking, Held.name(ask: answers)}) end)
    assert_receive {:init, from}
    :ok = fork_and_wait(session, "wait a", id: "a")
    first = await(fn -> name(context, "a") end)
    await(fn -> Names.whereis({:thread, Names.line(context.id, first)}) end)
    await(fn -> :sys.get_state(thread(context)).plugins.askers != [] end)
    refute_received {:waiting, "a", _tool, _held}

    GenServer.reply(from, :ok)
    assert Task.await(change) == :ok
    assert_receive {:waiting, "a", _tool, _held}
  end

  test "a fork whose Tape can't be read as it opens tries again", context do
    session = open(context)
    rest(context)

    FaultyTape.after_group(context.faults, 1, fn ->
      for _read <- 1..2, do: FaultyTape.break(context.faults, :read, {:after, fn -> :ok end})
      FaultyTape.break(context.faults, :read, :error)
    end)

    {tool, _held, _first} = running(context, session, "a")
    send(tool, {:say, "a"})
    assert await(fn -> outcome(context, "a") end) == {:ok, "a"}
  end

  test "a fork asks again when the process of the line it is from is gone", context do
    answers =
      start_link_supervised!(%{id: Answers, start: {GenServer, :start_link, [Answers, self()]}})

    session = open(context)
    GenServer.cast(answers, :wait)

    # It has to wait for this change.
    change = Task.async(fn -> Shifu.add_plugin(session, {Asking, Held.name(ask: answers)}) end)
    assert_receive {:init, _from}
    :ok = fork_and_wait(session, "wait a", id: "a")
    await(fn -> :sys.get_state(thread(context)).plugins.askers != [] end)
    Process.exit(thread(context), :kill)
    assert {:error, _reason} = Task.await(change)

    assert_receive {:waiting, "a", _tool, _held}
  end

  test "what a fork shares is there while a plugin without processes is told", context do
    session = open(context, plugins: [{Tagged, as: :main, key: :main, tag: "main"}])
    {_tool, _held, first} = running(context, session, "a")
    line = Names.line(context.id, first)
    test = self()
    # Or what the main line still writes is what breaks.
    rest(context)

    # Quiet has said what it brings by then, and is told once the list is written.
    FaultyTape.break(context.faults, :append, fn _id, ^first, _expected, _entries, _opts ->
      :ok = :sys.suspend(Names.whereis({:plugin, line, Quiet}))
      send(test, :written)
      :ok
    end)

    assert Shifu.add_plugin(session, Quiet, line: first) == :ok
    assert_received :written
    assert :sys.get_state(Names.whereis({:thread, line})).plugins.telling == Quiet
    assert tag(context, session, first, :main, "t1") == "main"
    :ok = :sys.resume(Names.whereis({:plugin, line, Quiet}))
  end

  test "a fork reads its list again if the Tape can't be read", context do
    session = open(context)
    rest(context)

    FaultyTape.after_group(context.faults, 1, fn ->
      FaultyTape.break(context.faults, :read, :error)
    end)

    {tool, _held, _first} = running(context, session, "a")
    send(tool, {:say, "a"})
    assert await(fn -> outcome(context, "a") end) == {:ok, "a"}
  end

  test "a plugin of a fork whose process breaks while init is asked is asked again", context do
    answers =
      start_link_supervised!(%{id: Answers, start: {GenServer, :start_link, [Answers, self()]}})

    session = open(context)
    :ok = GenServer.cast(answers, :wait)
    :ok = fork_and_wait(session, "hi", id: "a", plugins: list(context, [{Asking, ask: answers}]))
    assert_receive {:init, _from}
    GenServer.cast(answers, :ok)
    first = Names.line(context.id, name(context, "a"))
    Process.exit(Names.whereis({:plugin, first, Asking}), :kill)
    assert await(fn -> outcome(context, "a") end) == {:ok, ~s(done: "hi")}
  end

  describe "a fork shares again" do
    setup context do
      session = open(context, plugins: [{Tagged, as: :main, key: :main, tag: "main"}])
      {_tool, _held, first} = running(context, session, "a")
      # It has heard of what the fork shares.
      await(fn -> sharing?(context) end)
      %{session: session, fork: first}
    end

    defp sharing?(context) do
      with pid when pid != nil <- thread(context) do
        %{plugins: %{sharers: sharers}} = :sys.get_state(pid)
        Enum.any?(sharers, fn {_fork, ids} -> {Tagged, :main} in ids end)
      end
    end

    test "with a main line whose process started again", context do
      %{session: session, fork: first} = context
      shared = processes(context, "main", {Tagged, :main})
      crash(context)
      await(fn -> sharing?(context) end)
      assert Shifu.remove_plugin(session, {Tagged, :main}) == {:error, :busy}
      assert tag(context, session, first, :main, "t1") == "main"
      assert processes(context, "main", {Tagged, :main}) not in [nil, shared]
      assert processes(context, first, {Tagged, :main}) == nil
    end

    test "and a change that waits for a plugin to work again is over then", context do
      %{session: session, owner: test} = context
      mood = :counters.new(1, [])

      # On the stop: breaks at first, hangs once that is asked for, and works after that.
      on_stop = fn
        0 ->
          raise "oops"

        1 ->
          :ok = :counters.put(mood, 1, 2)
          send(test, :hangs)
          Process.sleep(:infinity)

        2 ->
          :ok
      end

      apply = fn state, entry ->
        if match?(%{type: :stop_requested, data: %{stop_id: "s1"}}, entry),
          do: on_stop.(:counters.get(mood, 1))

        state
      end

      context = %{context | toolbox: Map.put(context.toolbox, "hold", Forked.held(test, "hold"))}
      own = list(context, [{Step, apply_entry: apply}])
      {_tool, _held, second} = running(context, session, "b", plugins: own)
      # What is stopped is another call, so the fork has something to do all along.
      :ok = push_and_wait(session, {:call, "hold", %{}}, id: "c1", line: second)
      assert_receive {:waiting, "hold", _tool, held}
      :ok = Shifu.stop(session, "s1", held.call_id, %{}, line: second)
      fork = Names.whereis({:thread, Names.line(context.id, second)})

      # It breaks on that stop, and hangs with the next try, which the change waits behind.
      await(fn -> :sys.get_state(fork).runtime.replays > 0 end)
      :ok = :counters.put(mood, 1, 1)
      adding = Task.async(fn -> Shifu.add_plugin(session, Notes, line: second) end)
      assert_receive :hangs

      await(fn ->
        put_off = :queue.to_list(:sys.get_state(fork).runtime.asked)
        Enum.any?(put_off, &match?(%{about: {:change, _change}}, &1))
      end)

      crash_plugin(context, {Tagged, :main})
      assert Task.await(adding) == {:error, :restarted}
      await(fn -> match?(%{state: :ready, behind: 0}, Shifu.status(session, line: second)) end)
      assert length(configured(context, second)) == 1
      assert Shifu.add_plugin(session, Notes, line: second) == :ok
    end

    test "once the processes it shares were started again", context do
      %{session: session, fork: first} = context
      shared = processes(context, "main", {Tagged, :main})
      crash_plugin(context, {Tagged, :main})
      assert await(fn -> tag(context, session, first, :main, "t1") == "main" end)
      assert processes(context, "main", {Tagged, :main}) not in [nil, shared]
      assert processes(context, first, {Tagged, :main}) == nil
      await(fn -> sharing?(context) end)
      assert Shifu.remove_plugin(session, {Tagged, :main}) == {:error, :busy}
    end

    test "what is left once the main line goes on without a plugin", context do
      %{session: session, fork: first} = context
      _state = rest(context)
      :ok = last_try(context, {Tagged, :main})
      Process.exit(plugin(context, {Tagged, :main}), :kill)

      for line <- ["main", first] do
        await(fn ->
          status = Shifu.status(session, line: line)
          match?(%{state: :ready, broken: [%{plugin: {Tagged, :main}}]}, status)
        end)
      end

      assert processes(context, first, {Tagged, :main}) == nil
    end
  end

  describe "a fork that runs a tool of a plugin which the line it is from gives up" do
    setup context do
      tools = %{"slow" => Forked.held(self(), "slow")}
      session = open(context, plugins: [{Toolbox, as: :slow, tools: tools, on_crash: :skip}])
      {_tool, _held, fork} = running(context, session, "a")
      :ok = push_and_wait(session, {:call, "slow", %{}}, id: "c1", line: fork)
      assert_receive {:waiting, "slow", tool, %{call_id: call_id}}
      :ok = Shifu.subscribe(session)

      _state = rest(context)
      :ok = last_try(context, {Toolbox, :slow})
      Process.exit(plugin(context, {Toolbox, :slow}), :kill)

      await(fn ->
        status = Shifu.status(session, line: fork)
        match?(%{state: :ready, broken: [%{plugin: {Toolbox, :slow}}]}, status)
      end)

      own = Names.whereis({:plugin, Names.line(context.id, fork), {Toolbox, :slow}})
      %{session: session, fork: fork, tool: tool, call_id: call_id, own: own}
    end

    defp result(context, line, call_id) do
      Enum.find_value(line(context, line), fn
        %{type: :call_finished, data: %{call_id: ^call_id} = data} -> {data.outcome, data.value}
        _another -> nil
      end)
    end

    test "gets the result, and the plugin stays until then", context do
      %{fork: fork, own: own, call_id: call_id} = context
      monitor = Process.monitor(own)
      send(context.tool, {:return, {:ok, "slowly"}})
      assert await(fn -> result(context, fork, call_id) end) == {:ok, "slowly"}
      assert_receive {:DOWN, ^monitor, :process, ^own, _reason}
      # It is there for that call only.
      again = push_and_wait(context.session, {:call, "slow", %{}}, id: "c2", line: fork)
      assert again == {:rejected, :not_registered}
    end

    test "can stop it", context do
      %{session: session, fork: fork, call_id: call_id} = context
      :ok = Shifu.stop(session, "s1", call_id, %{}, line: fork)
      assert await(fn -> result(context, fork, call_id) end) == {:cancelled, nil}
    end

    test "has the call fail if the plugin breaks there, too, and doesn't try that again",
         context do
      %{session: session, fork: fork, call_id: call_id, own: own} = context
      Process.exit(own, :kill)

      assert {:error, {:plugin_crashed, {Toolbox, :slow}}} =
               await(fn -> result(context, fork, call_id) end)

      assert %{state: :ready} = Shifu.status(session, line: fork)
      assert Names.whereis({:plugin, Names.line(context.id, fork), {Toolbox, :slow}}) == nil
      refute_received {:shifu, _id, {:notice, {:fork, ^fork, {:plugin_crashed, _crash}}}}
    end
  end

  test "another service gets the text and tools, not what the first one thought", context do
    test = self()
    events = {:response, 200, [{"content-type", "text/event-stream"}]}

    said = fn delta, reason ->
      chunk = %{choices: [%{index: 0, delta: delta, finish_reason: reason}]}
      [events, {:send, "data: #{JSON.encode!(chunk)}\n\ndata: [DONE]\n\n"}]
    end

    call = %{
      index: 0,
      id: "call_1",
      function: %{name: "lookup", arguments: "{}"},
      extra_content: "signed by the first"
    }

    service =
      FakeService.start(fn %{url: url, body: body} ->
        send(test, {:asked, url, JSON.decode!(body)})

        if body =~ ~s("tool"),
          do: said.(%{content: "found it", reasoning_content: "thought"}, "stop"),
          else: said.(%{reasoning_content: "thought", tool_calls: [call]}, "tool_calls")
      end)

    model = fn url ->
      [
        {Shifu.Plugins.Model, provider: {Shifu.Plugins.Model.OpenAI, base_url: url, req_options: service}},
        {DefaultLoop, model_params: %{model: "m"}},
        {Toolbox, tools: %{"lookup" => [run: fn _args, _context -> {:ok, "a"} end]}}
      ]
    end

    [model_plugin, loop, {Toolbox, tools: tools}] = model.("http://one.test")
    session = start(context, plugins: [model_plugin, loop], toolbox: Map.new(tools))
    :ok = send_and_wait(session, "m1", "look it up")
    assert_receive {:asked, "http://one.test" <> _path, _first}
    assert_receive {:asked, "http://one.test" <> _path, again}
    assert inspect(again) =~ "thought"
    assert inspect(again) =~ "signed by the first"
    await(fn -> Shifu.status(session).run == nil end)
    rest(context)

    :ok = fork_and_wait(session, "go on", id: "a", plugins: Held.name(model.("http://two.test")))

    assert_receive {:asked, "http://two.test" <> _path, %{"messages" => messages}}
    refute inspect(messages) =~ "thought"
    refute inspect(messages) =~ "signed by the first"
    assert Enum.any?(messages, &match?(%{"tool_calls" => [%{"id" => "call_1"}]}, &1))
    assert Enum.any?(messages, &match?(%{"content" => "found it"}, &1))
    assert await(fn -> outcome(context, "a") end) == {:ok, "found it"}
  end

  # A Session with Secrets on the main line and others on a fork, whose `"fetch"`
  # tool tells the test what it got.
  defp two_keepers(context) do
    test = self()

    fetch = fn _args, context ->
      got = Secrets.fetch(context, Secrets.secret("token"))
      send(test, {:fetched, got})
      {:ok, "got #{inspect(got)}"}
    end

    context = %{context | toolbox: Map.put(context.toolbox, "fetch", run: fetch)}
    session = open(context, plugins: [{Secrets, secrets: %{"token" => &__MODULE__.secret/0}}])
    own = list(context, [{Secrets, secrets: %{"token" => &__MODULE__.other_secret/0}}])
    {_tool, _held, first} = running(context, session, "a", plugins: own)
    %{session: session, line: first, key: Names.line(context.id, first)}
  end

  defp gone(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  # Only once there is a process again that says what to take out.
  defp written_without_secrets(context, %{line: line}) do
    await(fn ->
      Enum.any?(line(context, line), &match?(%{data: %{value: "got " <> _rest}}, &1))
    end)

    on_tape = inspect(tape(context), limit: :infinity, printable_limit: :infinity)
    refute on_tape =~ @token
    refute on_tape =~ @other
  end

  test "a fork whose own process is gone doesn't find that of the main line", context do
    %{session: session, key: line, line: first} = keepers = two_keepers(context)
    keeper = await(fn -> Names.whereis({:child, line, Secrets}) end)
    supervisor = Names.whereis({:plugin_children, line, Secrets})
    # So it isn't started again before the test is done.
    :ok = :sys.suspend(supervisor)
    gone(keeper)

    # What is read isn't written while nobody can say what to take out, so nobody has it.
    :ok = push_and_wait(session, {:call, "fetch", %{}}, id: "c1", line: first)
    refute_receive {:fetched, _got}, 200
    assert Names.whereis({:child, context.id, Secrets}) != nil
    :ok = :sys.resume(supervisor)
    assert_receive {:fetched, got}, 3_000
    assert got == {:error, {:secret_unavailable, "token"}}
    written_without_secrets(context, keepers)
  end

  test "nor while the process of its plugin is gone too", context do
    %{key: line, line: first} = keepers = two_keepers(context)
    await(fn -> Names.whereis({:child, line, Secrets}) end)
    plugins = Names.whereis({:plugins, line})
    # So that one isn't started again before the test is done.
    :ok = :sys.suspend(plugins)
    gone(Names.whereis({:plugin, line, Secrets}))
    await(fn -> Names.whereis({:child, line, Secrets}) == nil end)

    name = context.id |> Shifu.thread(first) |> Shifu.Plugin.name(Secrets)
    assert GenServer.whereis(name) == nil
    assert Names.whereis({:child, context.id, Secrets}) != nil

    :ok = :sys.resume(plugins)
    await(fn -> GenServer.whereis(name) end)
    :ok = push_and_wait(keepers.session, {:call, "fetch", %{}}, id: "c1", line: first)
    assert_receive {:fetched, {:ok, @other}}
    written_without_secrets(context, keepers)
  end

  test "each line takes out the secrets with a list of its own", context do
    echo = fn _args, context ->
      {:ok, value} = Secrets.fetch(context, Secrets.secret("token"))
      {:ok, "it is #{value}"}
    end

    context = %{context | toolbox: Map.put(context.toolbox, "echo", run: echo)}
    session = open(context, plugins: [{Secrets, secrets: %{"token" => &__MODULE__.secret/0}}])
    own = list(context, [{Secrets, secrets: %{"token" => &__MODULE__.other_secret/0}}])
    {_tool, _held, first} = running(context, session, "a", plugins: own)

    :ok = push_and_wait(session, {:call, "echo", %{}}, id: "c1", line: first)
    :ok = push_and_wait(session, {:call, "echo", %{}}, id: "c2")

    results = fn line ->
      for %{type: :call_finished, data: %{value: "it is " <> value}} <- line(context, line),
          do: value
    end

    assert await(fn -> results.(first) == ["[secret:token]"] end)
    assert await(fn -> results.("main") == ["[secret:token]"] end)
    assert Enum.any?(line(context, first), &match?(%{data: %{tool: "read_secret"}}, &1))
    on_tape = inspect(tape(context), limit: :infinity, printable_limit: :infinity)
    refute on_tape =~ @token
    refute on_tape =~ @other
  end
end
