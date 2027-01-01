defmodule Shifu.Plugins.SecretsForkTest do
  @moduledoc "`Shifu.Plugins.Secrets` with forks, whose lines have secrets of their own."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Entry
  alias Shifu.Forked
  alias Shifu.Held
  alias Shifu.Kernel.Names
  alias Shifu.Plugins.Secrets
  alias Shifu.SmallLoop
  alias Shifu.Toolbox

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
    do: Held.name(plugins ++ [SmallLoop, {Toolbox, tools: context.toolbox}])

  defp open(context, opts) do
    {plugins, opts} = Keyword.pop(opts, :plugins, [])
    start(context, [plugins: plugins ++ Forked.plugins(), toolbox: context.toolbox] ++ opts)
  end

  defp running(context, session, id, opts \\ []) do
    :ok = fork_and_wait(session, "wait #{id}", [id: id] ++ opts)
    assert_receive {:waiting, ^id, tool, held}
    {tool, held, name(context, id)}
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

  test "each line takes out the secrets that it has read", context do
    echo = fn _args, context ->
      {:ok, value} = Secrets.fetch(context, Secrets.secret("token"))
      send(context.session.assigns.test, {:read, context.line, Secrets.redact(context, value)})
      {:ok, "it is #{value}"}
    end

    context = %{context | toolbox: Map.put(context.toolbox, "echo", run: echo)}
    session = open(context, plugins: [{Secrets, secrets: %{"token" => &__MODULE__.secret/0}}])
    :ok = Shifu.assign(session, :test, context.owner)
    {_tool, _held, first} = running(context, session, "a")

    :ok = push_and_wait(session, {:call, "echo", %{}}, id: "c1", line: first)

    assert_receive {:read, ^first, "[secret:token]"}
    :ok = push_and_wait(session, {:call, "echo", %{}}, id: "c2", line: first)
    assert_receive {:read, ^first, "[secret:token]"}

    assert await(fn ->
             Enum.find_value(line(context, first), fn
               %{type: :call_finished, data: %{value: "it is " <> value}} -> value
               _other -> nil
             end)
           end) == "[secret:token]"

    refute inspect(tape(context), limit: :infinity, printable_limit: :infinity) =~ @token
  end

  test "a secret that a call has read is taken out of it after a fork has left it", context do
    test = context.owner

    late = fn _args, context ->
      {:ok, value} = Secrets.fetch(context, Secrets.secret("token"))
      send(test, {:holding, self(), context.call_id})
      receive(do: (:go_on -> {:ok, "it is #{value}"}))
    end

    context = %{context | toolbox: Map.put(context.toolbox, "late", run: late)}
    session = open(context, plugins: [{Secrets, secrets: %{"token" => &__MODULE__.secret/0}}])
    :ok = push_and_wait(session, {:call, "late", %{}}, id: "c1", background: true)
    assert_receive {:holding, call, id}

    {_tool, _held, first} = running(context, session, "a")
    left = Entry.call_finished(id, :cancelled, :forked).data
    assert Enum.any?(line(context, first), &(&1.data == left))

    send(call, :go_on)

    result =
      await(fn ->
        Enum.find(line(context, "main"), &match?(%{data: %{call_id: ^id, outcome: _outcome}}, &1))
      end)

    assert result.data.value == "it is [secret:token]"
    refute inspect(tape(context), limit: :infinity, printable_limit: :infinity) =~ @token
  end
end
