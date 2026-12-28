defmodule Shifu.BranchPluginsTest do
  @moduledoc "Branches with a list of plugins of their own."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.DefaultLoop
  alias Shifu.FakeService
  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Held
  alias Shifu.Kernel.Names
  alias Shifu.Secrets
  alias Shifu.Toolbox

  # A plugin with a process that holds its `:tag`, and a tool that says it.
  defmodule Tagged do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(agent, opts) do
      key = {__MODULE__, opts[:key]}
      name = Shifu.Plugin.name(agent, key)

      run = fn _args, context ->
        {:ok, Elixir.Agent.get(Shifu.Plugin.name(context.agent, key), & &1)}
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
    def init(_agent, _opts), do: %{private: %{seen: []}}

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :input_received, data: %{content: content}}),
      do: put_private(session, :seen, [content | session.private.seen])

    def apply_entry(session, _entry), do: session
  end

  # Its `init` does what the process in `:ask` says.
  defmodule Asking do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_agent, opts) do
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

  @env "SHIFU_BRANCH_PLUGINS_TEST_SECRET"
  @other_env "SHIFU_BRANCH_PLUGINS_TEST_OTHER"
  @token "made-up-token-of-main"
  @other "made-up-token-of-a-branch"

  setup_all do
    # Only the tests of this module read them.
    System.put_env(@env, @token)
    System.put_env(@other_env, @other)
  end

  setup do
    test = self()
    %{owner: test, toolbox: Forked.toolbox(test)}
  end

  # A list for a branch, with the loop and the tools that all of them need.
  defp list(context, plugins),
    do: Held.name(plugins ++ [{DefaultLoop, retry_delay: 0}, {Toolbox, tools: context.toolbox}])

  defp open(context, opts \\ []) do
    {plugins, opts} = Keyword.pop(opts, :plugins, [])
    start(context, [plugins: plugins ++ Forked.plugins(), toolbox: context.toolbox] ++ opts)
  end

  defp running(context, agent, id, opts \\ []) do
    :ok = Shifu.fork(agent, "wait #{id}", [id: id] ++ opts)
    assert_receive {:waiting, ^id, tool, held}
    {tool, held, name(context, id)}
  end

  defp ids(data), do: Enum.map(data.plugins, &elem(&1, 0))

  defp configured(context, branch),
    do: for(%{type: :configured, data: data} <- line(context, branch), do: data)

  defp runtime(context, branch),
    do: :sys.get_state(Names.whereis({:branch, Names.line(context.id, branch)})).runtime

  defp private(context, branch, plugin),
    do: runtime(context, branch).kernel.session.private[plugin]

  defp processes(context, branch, plugin),
    do: Names.whereis({:plugin, Names.line(context.id, branch), plugin})

  # What a tool of `Tagged` answers on a line.
  defp tag(context, agent, branch, as, id) do
    :ok = Shifu.call(agent, "tag_#{as}", %{}, id: id, branch: branch)

    await(fn ->
      entries = line(context, branch)
      source = {:app, id}

      with %{number: number} <- Enum.find(entries, &match?(%{data: %{source: ^source}}, &1)),
           %{data: %{value: value}} <-
             Enum.find(entries, &match?(%{data: %{call_id: ^number, value: _value}}, &1)),
           do: value
    end)
  end

  test "a fork takes a named list or one of its own, and writes the list", context do
    research = list(context, [Notes])
    agent = open(context, branches: %{"research" => [plugins: research]})

    {_tool, _held, first} = running(context, agent, "a", config: "research")

    {_tool, _held, second} =
      running(context, agent, "b", plugins: list(context, [{Tagged, as: :b, key: :b, tag: 2}]))

    assert [data] = configured(context, first)
    assert ids(data) == [Notes, DefaultLoop, Toolbox]
    assert [data] = configured(context, second)
    assert ids(data) == [Tagged, DefaultLoop, Toolbox]

    refute Enum.any?(tape(context), fn
             %{type: :call_requested, data: %{args: args}} -> is_map_key(args, :config)
             _other -> false
           end)

    # Sent again, it is the same one, whatever it names by now.
    assert Shifu.fork(agent, "x", id: "a", config: "gone") == :ok
  end

  test "a fork with a list that can't be is refused, and nothing is written", context do
    agent = open(context)
    :ok = send_and_wait(agent, "m1", "hi")
    rest(context)
    before = tape(context)

    assert Shifu.fork(agent, "x", id: "a", config: "research") ==
             {:error, {:no_such_config, "research"}}

    assert Shifu.fork(agent, "x", id: "a", plugins: [String]) ==
             {:error, {:no_callbacks, String}}

    assert {:error, {:unstorable_option, Notes, :pid}} =
             Shifu.fork(agent, "x", id: "a", plugins: [{Notes, pid: self()}])

    assert_raise ArgumentError, ~r/:config or :plugins/, fn ->
      Shifu.fork(agent, "x", id: "a", config: "research", plugins: [])
    end

    assert tape(context) == before
  end

  test "a change of the plugins on one line leaves the other as it was", context do
    agent = open(context)
    {_tool, _held, first} = running(context, agent, "a")
    main = runtime(context, nil).kernel.config.plugins

    assert Shifu.add_plugin(agent, Notes, branch: first) == :ok
    :ok = Shifu.append(agent, "n1", Shifu.Entry.custom("note", 1), branch: first)
    assert runtime(context, nil).kernel.config.plugins == main
    assert private(context, nil, Notes) == nil
    assert private(context, first, Notes) != nil

    assert Shifu.add_plugin(agent, {Tagged, as: :main, key: :main, tag: 1}) == :ok
    assert processes(context, first, {Tagged, :main}) == nil
    assert Shifu.status(agent, branch: first).plugins[{Tagged, :main}] == nil

    assert Shifu.add_plugin(agent, {Tagged, as: :own, key: :own, tag: 2}, branch: first) == :ok
    await(fn -> processes(context, first, {Tagged, :own}) end)
    assert Shifu.update_plugin(agent, {Tagged, :own}, [key: :own, tag: 3], branch: first) == :ok
    assert await(fn -> tag(context, agent, first, :own, "t1") == 3 end)

    own = processes(context, first, {Tagged, :own})
    monitor = Process.monitor(own)
    assert Shifu.remove_plugin(agent, {Tagged, :own}, branch: first) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^own, _reason}
    assert processes(context, nil, {Tagged, :main}) != nil
  end

  test "only a plugin that is another one gets processes of its own", context do
    one = {Tagged, as: :one, key: :one, tag: "main"}
    two = {Tagged, as: :two, key: :two, tag: "shared"}
    agent = open(context, plugins: [one, two])
    await(fn -> processes(context, nil, {Tagged, :two}) end)

    own = list(context, [{Tagged, as: :one, key: :one, tag: "branch"}, two])
    {_tool, held, first} = running(context, agent, "a", plugins: own)
    mine = await(fn -> processes(context, first, {Tagged, :one}) end)

    assert mine != processes(context, nil, {Tagged, :one})
    assert processes(context, first, {Tagged, :two}) == nil

    # Each finds its own, and the shared one where it has none.
    assert tag(context, agent, first, :one, "t1") == "branch"
    assert tag(context, agent, nil, :one, "t2") == "main"
    assert tag(context, agent, first, :two, "t3") == "shared"
    assert held.agent != agent
    assert Shifu.status(held.agent).position > 0

    # What it shares stays as long as it is there, what it doesn't can change.
    assert Shifu.update_plugin(agent, {Tagged, :two}, key: :two, tag: "new") == {:error, :busy}
    assert Shifu.remove_plugin(agent, {Tagged, :two}) == {:error, :busy}
    assert Shifu.update_plugin(agent, {Tagged, :one}, key: :one, tag: "newer") == :ok
    assert await(fn -> tag(context, agent, nil, :one, "t4") == "newer" end)
    assert tag(context, agent, first, :one, "t5") == "branch"

    # Nor once the branch has one of its own.
    assert Shifu.update_plugin(agent, {Tagged, :two}, [key: :two, tag: "of a"], branch: first) ==
             :ok

    assert await(fn ->
             Shifu.update_plugin(agent, {Tagged, :two}, key: :two, tag: "new") == :ok
           end)

    assert tag(context, agent, first, :two, "t6") == "of a"
  end

  test "a branch in a branch shares with the one it is from, and holds up its changes",
       context do
    agent = open(context, plugins: [{Tagged, as: :main, key: :main, tag: "main"}])

    own =
      list(context, [
        {Tagged, as: :main, key: :main, tag: "main"},
        {Tagged, as: :own, key: :own, tag: "first"}
      ])

    {tool, _held, first} = running(context, agent, "a", plugins: own)
    await(fn -> processes(context, first, {Tagged, :own}) end)

    :ok = Shifu.fork(agent, "wait b", id: "b", branch: first)
    assert_receive {:waiting, "b", inner, held}
    second = held.branch
    assert second =~ "#{first}/"

    assert tag(context, agent, second, :own, "t1") == "first"
    assert tag(context, agent, second, :main, "t2") == "main"
    assert Shifu.remove_plugin(agent, {Tagged, :own}, branch: first) == {:error, :busy}
    assert Shifu.remove_plugin(agent, {Tagged, :main}) == {:error, :busy}

    send(inner, {:say, "b"})
    send(tool, {:say, "a"})
    await(fn -> outcome(context, "a") end)
    assert await(fn -> Shifu.remove_plugin(agent, {Tagged, :main}) == :ok end)
  end

  test "the state of a branch with another list is that of having had it from the start",
       context do
    agent = open(context)
    :ok = send_and_wait(agent, "m1", "hi")
    rest(context)

    {_tool, _held, first} = running(context, agent, "a", plugins: list(context, [Notes]))

    assert await(fn -> private(context, first, Notes) == %{seen: ["wait a", "hi"]} end)
    assert private(context, nil, Notes) == nil
  end

  test "a branch goes on with its own list after a restart", context do
    agent = open(context)
    own = list(context, [{Tagged, as: :own, key: :own, tag: "kept"}])
    {_tool, _held, first} = running(context, agent, "a", plugins: own)
    :ok = Shifu.close_session(context.id)

    agent = open(context)
    assert_receive {:waiting, "a", _tool, held}
    assert held.branch == first
    assert tag(context, agent, first, :own, "t1") == "kept"
    assert processes(context, nil, {Tagged, :own}) == nil
  end

  test "a branch with plugins that don't work ends with that", context do
    {:ok, answers} = GenServer.start_link(Answers, self())
    agent = open(context)
    GenServer.cast(answers, :fail)

    :ok =
      Shifu.fork(agent, "x", id: "a", plugins: list(context, [{Asking, ask: answers}]))

    assert {:error, %Shifu.PluginCrash{}} = await(fn -> outcome(context, "a") end)
  end

  test "a branch that is on the Tape asks again until its plugins work", context do
    {:ok, answers} = GenServer.start_link(Answers, self())
    agent = open(context)
    own = list(context, [{Asking, ask: answers}])
    {_tool, _held, first} = running(context, agent, "a", plugins: own)
    :ok = Shifu.close_session(context.id)

    GenServer.cast(answers, :fail)
    _agent = open(context)

    manager = await(fn -> Names.whereis({:plugin_manager, Names.line(context.id, first)}) end)
    await(fn -> :sys.get_state(manager).retrying? end)
    refute outcome(context, "a")
    GenServer.cast(answers, :ok)

    assert_receive {:waiting, "a", tool, _held}, 2_000
    send(tool, {:say, "a"})
    assert await(fn -> outcome(context, "a") end) == {:ok, "a"}
  end

  test "a branch waits for a change of the line it is from", context do
    {:ok, answers} = GenServer.start_link(Answers, self())
    agent = open(context)
    GenServer.cast(answers, :wait)

    change = Task.async(fn -> Shifu.add_plugin(agent, {Asking, Held.name(ask: answers)}) end)
    assert_receive {:init, from}
    :ok = Shifu.fork(agent, "wait a", id: "a")
    first = await(fn -> name(context, "a") end)
    await(fn -> Names.whereis({:plugin_manager, Names.line(context.id, first)}) end)
    refute_received {:waiting, "a", _tool, _held}

    GenServer.reply(from, :ok)
    assert Task.await(change) == :ok
    assert_receive {:waiting, "a", _tool, _held}
  end

  test "a branch whose Tape can't be read as it opens tries again", context do
    agent = open(context)
    rest(context)

    FaultyTape.after_group(context.faults, 1, fn ->
      for _read <- 1..2, do: FaultyTape.break(context.faults, :read, {:after, fn -> :ok end})
      FaultyTape.break(context.faults, :read, :error)
    end)

    {tool, _held, _first} = running(context, agent, "a")
    send(tool, {:say, "a"})
    assert await(fn -> outcome(context, "a") end) == {:ok, "a"}
  end

  test "a branch asks again when the manager of the line it is from is gone", context do
    agent = open(context)
    rest(context)
    manager = Names.whereis({:plugin_manager, context.id})
    :ok = :sys.suspend(manager)
    :ok = Shifu.fork(agent, "wait a", id: "a")
    await(fn -> Process.info(manager, :message_queue_len) != {:message_queue_len, 0} end)
    Process.exit(manager, :kill)

    assert_receive {:waiting, "a", _tool, _held}, 2_000

    # What a branch says that hasn't asked this one is left.
    after_it = await(fn -> Names.whereis({:plugin_manager, context.id}) end)
    GenServer.cast(after_it, {:shares, self(), [DefaultLoop]})
    assert :sys.get_state(after_it).sharers[self()] == nil
  end

  test "a branch reads its list again if the Tape can't be read", context do
    agent = open(context)
    rest(context)

    FaultyTape.after_group(context.faults, 1, fn ->
      FaultyTape.break(context.faults, :read, :error)
    end)

    {tool, _held, _first} = running(context, agent, "a")
    send(tool, {:say, "a"})
    assert await(fn -> outcome(context, "a") end) == {:ok, "a"}
  end

  test "a branch shares again with a manager of the main line that started again", context do
    agent = open(context, plugins: [{Tagged, as: :main, key: :main, tag: "main"}])
    {_tool, _held, first} = running(context, agent, "a")
    line = Names.line(context.id, first)
    before = Names.whereis({:plugin_manager, line})

    Process.exit(Names.whereis({:plugin_manager, context.id}), :kill)
    await(fn -> Names.whereis({:plugin_manager, line}) not in [nil, before] end)

    await(fn ->
      manager = Names.whereis({:plugin_manager, context.id})
      manager && :sys.get_state(manager).sharers != %{}
    end)

    assert await(fn ->
             Shifu.remove_plugin(agent, {Tagged, :main}) == {:error, :busy}
           end)

    assert await(fn -> tag(context, agent, first, :main, "t1") == "main" end)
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
        {Shifu.Model, provider: {Shifu.Model.OpenAI, base_url: url, req_options: service}},
        {DefaultLoop, retry_delay: 0, model_params: %{model: "m"}},
        {Toolbox, tools: %{"lookup" => [run: fn _args, _context -> {:ok, "a"} end]}}
      ]
    end

    [model_plugin, loop, {Toolbox, tools: tools}] = model.("http://one.test")
    agent = start(context, plugins: [model_plugin, loop], toolbox: Map.new(tools))
    :ok = send_and_wait(agent, "m1", "look it up")
    assert_receive {:asked, "http://one.test" <> _path, _first}
    assert_receive {:asked, "http://one.test" <> _path, again}
    assert inspect(again) =~ "thought"
    assert inspect(again) =~ "signed by the first"
    rest(context)

    :ok = Shifu.fork(agent, "go on", id: "a", plugins: Held.name(model.("http://two.test")))

    assert_receive {:asked, "http://two.test" <> _path, %{"messages" => messages}}
    refute inspect(messages) =~ "thought"
    refute inspect(messages) =~ "signed by the first"
    assert Enum.any?(messages, &match?(%{"tool_calls" => [%{"id" => "call_1"}]}, &1))
    assert Enum.any?(messages, &match?(%{"content" => "found it"}, &1))
    assert await(fn -> outcome(context, "a") end) == {:ok, "found it"}
  end

  # A Session with Secrets on the main line and others on a branch, whose `"fetch"`
  # tool tells the test what it got.
  defp two_keepers(context) do
    test = self()

    fetch = fn _args, context ->
      got = Secrets.fetch(context, Shifu.secret("token"))
      send(test, {:fetched, got})
      {:ok, "got #{inspect(got)}"}
    end

    context = %{context | toolbox: Map.put(context.toolbox, "fetch", run: fetch)}
    agent = open(context, plugins: [{Secrets, secrets: %{"token" => {:env, @env}}}])
    own = list(context, [{Secrets, secrets: %{"token" => {:env, @other_env}}}])
    {_tool, _held, first} = running(context, agent, "a", plugins: own)
    %{agent: agent, branch: first, line: Names.line(context.id, first)}
  end

  defp gone(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  defp fetch_fails(%{agent: agent, branch: branch}) do
    :ok = Shifu.call(agent, "fetch", %{}, id: "c1", branch: branch)
    assert_receive {:fetched, got}, 2_000
    assert got == {:error, {:secret_unavailable, "token"}}
  end

  # Only once there is a process again that says what to take out.
  defp written_without_secrets(context, %{branch: branch}) do
    await(fn ->
      Enum.any?(line(context, branch), &match?(%{data: %{value: "got " <> _rest}}, &1))
    end)

    on_tape = inspect(tape(context), limit: :infinity, printable_limit: :infinity)
    refute on_tape =~ @token
    refute on_tape =~ @other
  end

  test "a branch whose own process is gone doesn't find that of the main line", context do
    %{line: line} = session = two_keepers(context)
    keeper = await(fn -> Names.whereis({:child, line, Secrets}) end)
    supervisor = Names.whereis({:plugin, line, Secrets})
    # So it isn't started again before the test is done.
    :ok = :sys.suspend(supervisor)
    gone(keeper)

    fetch_fails(session)
    assert Names.whereis({:child, context.id, Secrets}) != nil
    :ok = :sys.resume(supervisor)
    written_without_secrets(context, session)
  end

  test "nor while the manager of the branch is gone too", context do
    %{line: line} = session = two_keepers(context)
    await(fn -> Names.whereis({:child, line, Secrets}) end)
    plugins = Names.whereis({:plugins, line})
    :ok = :sys.suspend(plugins)
    gone(Names.whereis({:plugin_manager, line}))
    gone(Names.whereis({:plugin, line, Secrets}))
    await(fn -> Names.whereis({:child, line, Secrets}) == nil end)

    fetch_fails(session)
    :ok = :sys.resume(plugins)
    written_without_secrets(context, session)
  end

  test "each line takes out the secrets with a list of its own", context do
    echo = fn _args, context ->
      {:ok, value} = Secrets.fetch(context, Shifu.secret("token"))
      {:ok, "it is #{value}"}
    end

    context = %{context | toolbox: Map.put(context.toolbox, "echo", run: echo)}
    agent = open(context, plugins: [{Secrets, secrets: %{"token" => {:env, @env}}}])
    own = list(context, [{Secrets, secrets: %{"token" => {:env, @other_env}}}])
    {_tool, _held, first} = running(context, agent, "a", plugins: own)

    :ok = Shifu.call(agent, "echo", %{}, id: "c1", branch: first)
    :ok = Shifu.call(agent, "echo", %{}, id: "c2")

    results = fn branch ->
      for %{type: :call_finished, data: %{value: "it is " <> value}} <- line(context, branch),
          do: value
    end

    assert await(fn -> results.(first) == ["[secret:token]"] end)
    assert await(fn -> results.(nil) == ["[secret:token]"] end)
    assert Enum.any?(line(context, first), &match?(%{data: %{tool: "read_secret"}}, &1))
    on_tape = inspect(tape(context), limit: :infinity, printable_limit: :infinity)
    refute on_tape =~ @token
    refute on_tape =~ @other
  end
end
