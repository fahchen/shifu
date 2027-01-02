defmodule Shifu.Plugins.BashTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Plugins.Bash
  alias Shifu.Plugins.Secrets

  @moduletag :tmp_dir
  @env "SHIFU_BASH_TEST_TOKEN"

  # No other test reads this variable.
  setup_all do
    System.put_env(@env, "made-up-token")
    on_exit(fn -> System.delete_env(@env) end)
  end

  defp open(context, opts \\ [], others \\ []),
    do: start(context, plugins: [{Bash, Keyword.put(opts, :dir, context.tmp_dir)} | others])

  defp begin(session, command),
    do: :ok = push_and_wait(session, {:call, "bash", %{"command" => command}}, id: command)

  defp run(context, session, command) do
    begin(session, command)
    await_idle(context)

    %{data: data} =
      context |> entries() |> Enum.filter(&(&1.type == :call_finished)) |> List.last()

    {data.outcome, data.value}
  end

  test "returns the status and what was printed", context do
    session = open(context)

    assert run(context, session, "echo out; echo err >&2; exit 3") ==
             {:ok, %{status: 3, output: "out\nerr\n"}}

    # It isn't left waiting for an input.
    assert run(context, session, "cat; touch here") == {:ok, %{status: 0, output: ""}}
    assert File.ls!(context.tmp_dir) == ["here"]
    assert {:ok, %{output: "a\uFFFD"}} = run(context, session, "printf 'a\\xff'")
  end

  test "names an option that is wrong, and shows no value" do
    for {option, wrong} <- [
          dir: "",
          dir: ~c"whisper",
          command_timeout: 0,
          command_timeout: "whisper",
          max_output: nil
        ] do
      error =
        assert_raise ArgumentError, fn -> Bash.init(Shifu.thread("bash"), [{option, wrong}]) end

      assert error.message =~ "#{inspect(option)} option"
      refute error.message =~ "whisper"
    end
  end

  test "shows all of the output while the command runs", context do
    session = open(context, max_output: 4)
    :ok = Shifu.subscribe(session)
    begin(session, "printf first; until [ -e go ]; do sleep 0.01; done; printf second")

    assert_receive {:shifu, _id, {:notice, {:output, call_id, "first"}}}
    assert Shifu.call_state(session, call_id) == {:ok, :running}
    File.touch!(Path.join(context.tmp_dir, "go"))
    assert_receive {:shifu, _id, {:notice, {:output, ^call_id, "second"}}}
    await_idle(context)
    assert [{^call_id, :ok, %{output: "[only the last 4 bytes]\ncond"}}] = outcomes(context)
  end

  test "has nothing to clean up if the output can't be taken" do
    output = %Bash.Output{emit: fn _piece -> :ok end, max: 1}
    {output, collect} = Collectable.into(output)
    assert collect.(output, :halt) == :ok
  end

  test "keeps the end of a long output", context do
    session = open(context, max_output: 4)
    assert {:ok, %{output: "1234"}} = run(context, session, "printf 1234")

    assert {:ok, %{output: "[only the last 4 bytes]\n2345"}} =
             run(context, session, "printf 12345")
  end

  describe "ends the command and what it has started" do
    # One in the group of the command, one with a group of its own, and the command.
    @starts """
    sleep 60 & echo $! > pids
    set -m; sleep 60 & echo $! >> pids
    echo $$ >> pids; mv pids started
    """

    defp started(context) do
      file = Path.join(context.tmp_dir, "started")
      await(fn -> File.exists?(file) end)
      pids = file |> File.read!() |> String.split()
      assert length(pids) == 3
      pids
    end

    defp ended?(pids) do
      {_output, status} = System.cmd("ps", ["-p", Enum.join(pids, ",")])
      status != 0
    end

    test "if the call is stopped", context do
      session = open(context)
      begin(session, @starts <> "wait")
      pids = started(context)
      refute ended?(pids)
      assert Shifu.stop(session, "s1", :run) == :ok
      await(fn -> ended?(pids) end)
    end

    test "if it takes too long", context do
      session = open(context, command_timeout: 1_000)
      begin(session, @starts <> "wait")
      pids = started(context)
      await(fn -> ended?(pids) end)
      await_idle(context)
      assert [{_call, :error, :timeout}] = endings(entries(context))
    end

    test "if the process of the line is killed", context do
      session = open(context)
      begin(session, @starts <> "wait")
      pids = started(context)
      session |> Shifu.thread() |> GenServer.whereis() |> Process.exit(:kill)
      await(fn -> ended?(pids) end)
    end

    test "if it ends itself", context do
      session = open(context)
      assert {:ok, %{status: 0}} = run(context, session, "sleep 60 & echo $! > started")
      pid = context.tmp_dir |> Path.join("started") |> File.read!() |> String.trim()
      await(fn -> ended?([pid]) end)
    end
  end

  test "doesn't wait for a process that it leaves in a group of its own", context do
    file = Path.join(context.tmp_dir, "started")
    on_exit(fn -> System.cmd("kill", ["-KILL", String.trim(File.read!(file))]) end)

    # It has the output open, and goes on.
    assert {:ok, %{status: 3, output: "hi\n"}} =
             run(context, open(context), "set -m; sleep 60 & echo $! > started; echo hi; exit 3")
  end

  describe "the variable of a secret" do
    @print "echo ${#{@env}-none}"

    test "is not there for the command", context do
      secrets = {Secrets, secrets: %{"token" => {:env, @env}}}
      session = open(context, [], [secrets])
      assert {:ok, %{output: "none\n"}} = run(context, session, @print)
    end

    test "is there without Shifu.Plugins.Secrets, which nobody has told of it", context do
      assert {:ok, %{output: "made-up-token\n"}} = run(context, open(context), @print)
    end

    test "is not there in a fork either", context do
      secrets = {Secrets, as: :keys, secrets: %{"token" => {:env, @env}}}
      session = open(context, [], [secrets])
      :ok = fork_and_wait(session, "go", id: "f1")
      [line] = Map.keys(Shifu.status(session).forks)

      call = {:call, "bash", %{"command" => @print}}
      :ok = push_and_wait(session, call, id: "c1", line: line)
      await(fn -> ended(context, line) == [ok: %{status: 0, output: "none\n"}] end)
    end

    defp ended(context, line) do
      for %{line: ^line, type: :call_finished, data: data} <- all_entries(context),
          match?({^line, _number}, data.call_id),
          do: {data.outcome, data.value}
    end

    test "fails the call if nobody can say which it is", context do
      secrets = {Secrets, secrets: %{"token" => {:env, @env}}}
      session = open(context, [], [secrets])
      await_idle(context)
      env = Shifu.Plugin.name(Shifu.thread(session), {Secrets, :env})
      supervisor = env |> GenServer.whereis() |> Process.info(:dictionary)
      [supervisor | _ancestors] = elem(supervisor, 1)[:"$ancestors"]
      :ok = Supervisor.terminate_child(supervisor, :env)

      assert {:error, {:exit, reason}} = run(context, session, @print)
      assert reason =~ "no process"
    end
  end
end
