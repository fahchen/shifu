defmodule Shifu.SecretsTest do
  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Kernel.Names
  alias Shifu.Secrets
  alias Shifu.Tape

  @moduletag :tmp_dir

  # Scoped: named after this module, set once and read by these tests only.
  @env "SHIFU_SECRETS_TEST_TOKEN"
  @unset "SHIFU_SECRETS_TEST_UNSET"
  @token "made-up-env-token-51c0"

  setup_all do
    System.put_env(@env, @token)
  end

  # Both ways to look into a Tape: the entries, and the raw lines of a file.
  setup context do
    storage =
      {Shifu.FaultyTape, adapter: Shifu.Tape.Jsonl, dir: context.tmp_dir, faults: context.faults}

    %{storage: storage, tape: Tape.new(context.id, storage)}
  end

  # A source that does what the Agent behind the key says.
  defmodule Vault do
    @behaviour Shifu.Secrets.Source

    @impl Shifu.Secrets.Source
    def fetch(session), do: Elixir.Agent.get(session, & &1).()
  end

  # Inside this module, so it is there before the first test runs.
  defmodule Guard do
    use Shifu.Scripted, only: [:propose, :check_entry]
  end

  # Can't do without the reads.
  defmodule Needs do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, _opts), do: %{required_tools: ["read_secret"]}
  end

  # Brings a process of its own, which reads for whoever asks it.
  defmodule Bridge do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(thread, _opts) do
      name = name(thread, __MODULE__)
      start = {Elixir.Agent, :start_link, [fn -> thread end, [name: name]]}
      %{children: [%{id: __MODULE__, start: start}]}
    end

    def fetch(thread, ref) do
      Elixir.Agent.get(name(thread, __MODULE__), &Secrets.fetch(&1, ref), :infinity)
    end
  end

  # A named function as a source.
  def from_function, do: {:ok, "made-up-function-token"}

  defp vault(answer) do
    {:ok, pid} = Elixir.Agent.start_link(fn -> answer end)
    pid
  end

  defp change(vault, answer), do: Elixir.Agent.update(vault, fn _old -> answer end)

  defp gives(value), do: fn -> {:ok, value} end

  # Says that it was asked.
  defp tells(test, value) do
    fn ->
      send(test, :asked)
      {:ok, value}
    end
  end

  # Says that it was asked, and answers once it is told to.
  defp hangs(test) do
    fn ->
      send(test, {:asked, self()})

      receive do
        {:answer, answer} -> answer
      end
    end
  end

  # A tool that reads, and tells the test instead of returning what it got.
  defp reads(refs) do
    test = self()

    run = fn _args, context ->
      send(test, {:context, context})
      send(test, {:fetched, Enum.map(refs, &Secrets.fetch(context, &1))})
      {:ok, "done"}
    end

    %{"open_issue" => [run: run]}
  end

  defp session(context, secrets_opts, refs, more \\ []) do
    session = start(context, plugins: [{Secrets, secrets_opts} | more], toolbox: reads(refs))
    :ok = Shifu.subscribe(session)
    session
  end

  defp open_issue(session, id \\ "c1", opts \\ []),
    do: :ok = Shifu.call(session, "open_issue", %{}, [id: id] ++ opts)

  defp finished(call) do
    assert_receive {:shifu, _id, {:entry, %{type: :call_finished, data: %{call_id: ^call} = d}}},
                   10_000

    d
  end

  defp run(context, secrets_opts, refs) do
    session = session(context, secrets_opts, refs)
    open_issue(session)
    assert_receive {:fetched, answers}, 10_000
    answers
  end

  # Without the lists of plugins, see `entries/1`.
  defp on_tape(context) do
    {:ok, %{"main" => entries}} = Tape.read(context.tape)
    Enum.reject(entries, &(&1.type == :plugins_changed))
  end

  defp raw(context) do
    [file] = Path.wildcard(Path.join(context.tmp_dir, "*/*.jsonl"))
    File.read!(file)
  end

  defp refute_on_tape(context, value) do
    refute inspect(on_tape(context), limit: :infinity, printable_limit: :infinity) =~ value
    refute raw(context) =~ value
  end

  describe "a read" do
    test "gives the tool the value, which is nowhere on the Tape", context do
      secrets = [secrets: %{"github" => {:env, @env}}]

      assert run(context, secrets, [Shifu.secret("github")]) == [{:ok, @token}]
      assert %{outcome: :ok} = finished({"main", 2})
      refute_on_tape(context, @token)
      assert raw(context) =~ "[secret:github]"
      assert [_request, _read, %{data: %{value: "[secret:github]"}} | _rest] = on_tape(context)
    end

    test "of a variable has the value of that time as its result", context do
      vault = vault(gives("small"))
      opts = [variables: %{"model" => {Vault, vault}}]

      assert run(context, opts, [Shifu.variable("model")]) == [{:ok, "small"}]
      assert %{outcome: :ok} = finished({"main", 2})
      change(vault, gives("large"))

      assert [_request, _read, %{data: %{outcome: :ok, value: "small"}} | _rest] =
               on_tape(context)
    end

    test "is on the Tape between the request and the outcome of the call that reads", context do
      run(context, [secrets: %{"github" => {:env, @env}}], [Shifu.secret("github")])
      finished({"main", 2})

      assert [
               %Entry{type: :call_requested, data: %{tool: "open_issue"}},
               %Entry{type: :call_requested, line: "main", number: 3, data: read},
               %Entry{type: :call_finished, data: %{call_id: {"main", 3}, outcome: :ok}},
               %Entry{type: :call_finished, data: %{call_id: {"main", 2}, outcome: :ok}}
             ] = on_tape(context)

      assert %{tool: "read_secret", args: %{name: "github", for: {"main", 2}}, background: false} =
               read

      assert read.meta == %{message: false}
    end

    test "is no part of the conversation and asks the model for nothing more", context do
      test = self()

      model = fn _args, context ->
        messages = context.session.assigns.messages
        send(test, {:asked_model, Map.keys(context.session.tools)})

        if Enum.any?(messages, &(&1.role == :tool)),
          do: {:ok, %{text: "done", tools: []}},
          else: {:ok, %{text: nil, tools: [%{name: "open_issue", args: %{}}]}}
      end

      toolbox = Map.put(reads([Shifu.secret("github")]), "model", run: model)
      plugins = [{Secrets, secrets: %{"github" => {:env, @env}}}, DefaultLoop]
      session = start(context, plugins: plugins, toolbox: toolbox)
      :ok = Shifu.subscribe(session)
      :ok = send_and_wait(session, "m1", "open an issue")
      assert_receive {:shifu, _id, {:entry, %{type: :run_finished}}}, 1_000

      assert_received {:asked_model, ["open_issue"]}
      assert_received {:asked_model, ["open_issue"]}
      refute_received {:asked_model, _tools}

      assert [%{role: :user}, %{role: :assistant}, %{role: :tool, name: "open_issue"}, last] =
               Shifu.status(session).assigns.messages

      assert last.role == :assistant
      assert Enum.count(on_tape(context), &match?(%{data: %{tool: "read_secret"}}, &1)) == 1
    end

    test "of each kind of source and of a value that is written down", context do
      opts = [
        variables: %{"org" => "acme", "tags" => ["a", "b"]},
        secrets: %{
          "env" => {:env, @env},
          "module" => {Vault, vault(gives("made-up-vault-token"))},
          "function" => &__MODULE__.from_function/0
        }
      ]

      refs = Enum.map(["env", "module", "function"], &Shifu.secret/1)
      refs = refs ++ [Shifu.variable("org"), Shifu.variable("tags")]

      assert run(context, opts, refs) == [
               {:ok, @token},
               {:ok, "made-up-vault-token"},
               {:ok, "made-up-function-token"},
               {:ok, "acme"},
               {:ok, ["a", "b"]}
             ]
    end

    test "asks the source each time, so a new value counts at once", context do
      test = self()
      vault = vault(tells(test, "made-up-first"))
      session = session(context, [secrets: %{"a" => {Vault, vault}}], [Shifu.secret("a")])
      # The check at the start
      assert_received :asked

      open_issue(session, "c1")
      assert_receive {:fetched, [ok: "made-up-first"]}
      assert_received :asked

      change(vault, tells(test, "made-up-second"))
      open_issue(session, "c2")
      assert_receive {:fetched, [ok: "made-up-second"]}
      assert_received :asked
      refute_received :asked
    end
  end

  describe "at the start" do
    defp starts(context, opts), do: starts_as_written(context, Shifu.Held.name(opts))

    defp starts_as_written(context, opts),
      do: Shifu.start_session(id: context.id, tape: context.storage, plugins: [{Secrets, opts}])

    test "a missing one fails it, with the names and no value", context do
      opts = [
        variables: %{"org" => {:env, @unset}},
        secrets: %{
          "present" => {:env, @env},
          "slack" => {:env, @unset},
          "empty" => {Vault, vault(gives(""))}
        }
      ]

      assert {:error, reason} = starts(context, opts)
      assert %Shifu.PluginCrash{reason: %ArgumentError{message: text}} = reason
      assert text =~ ~s(the secret "slack")
      assert text =~ ~s(the secret "empty")
      assert text =~ ~s(the variable "org")
      refute text =~ "present"
      refute inspect(reason, limit: :infinity, printable_limit: :infinity) =~ @token
    end

    test "a missing one that is optional doesn't", context do
      opts = [
        secrets: %{
          "env" => {:env, @unset, optional: true},
          "module" => {Vault, vault(fn -> {:error, :not_found} end), optional: true},
          "function" => {&__MODULE__.from_function/0, optional: true}
        }
      ]

      assert {:ok, _session} = starts(context, opts)
    end

    test "one that can't be reached is only logged", context do
      opts = [secrets: %{"down" => {Vault, vault(fn -> {:error, :unavailable} end)}}]

      log = capture_log(fn -> assert {:ok, _session} = starts(context, opts) end)

      assert log =~ ~s(can't reach the source of the secret "down")
    end

    test "a source that hangs has 5 seconds, then and when it is used", context do
      vault = vault(fn -> Process.sleep(:infinity) end)
      opts = [secrets: %{"slow" => {Vault, vault}}]
      {session, log} = with_log(fn -> session(context, opts, [Shifu.secret("slow")]) end)
      assert log =~ ~s(can't reach the source of the secret "slow")

      open_issue(session)

      assert_receive {:fetched, [error: {:secret_unavailable, "slow"}]}, 30_000
      assert %{outcome: :error, value: :unavailable} = finished({"main", 3})
    end

    test "options that are wrong are refused without their values", context do
      made_up = "made-up-plain-value"

      for {opts, what} <- [
            {[secrets: %{"a" => made_up}], ~s(the secret "a" isn't one)},
            {[secrets: %{"a" => fn -> {:ok, made_up} end}], "has to be a named function"},
            {[secrets: %{"a" => {fn -> {:ok, made_up} end, optional: true}}], "named function"},
            {[variables: %{"a" => &Function.identity/1}], "has to be a named function"},
            {[secrets: %{"a" => {__MODULE__, made_up}}], "without fetch/1"},
            {[secrets: %{"a" => {:env, "A", optional: made_up}}], "no boolean"},
            {[secrets: %{a: made_up}], "has to be a string"},
            {[secret: made_up], "unknown options"}
          ] do
        assert {:error, %Shifu.PluginCrash{reason: %ArgumentError{message: message}}} =
                 starts_as_written(context, opts)

        assert message =~ what
        refute message =~ made_up
      end
    end
  end

  describe "without a value" do
    test "each way has its error", context do
      not_found = vault(gives("there at the start"))
      down = vault(gives("there at the start"))

      opts = [
        secrets: %{"gone" => {Vault, not_found}, "down" => {Vault, down}},
        variables: %{
          "gone" => {Vault, not_found},
          "down" => {Vault, down},
          "empty" => {Vault, vault(gives("")), optional: true}
        }
      ]

      refs =
        Enum.map(["gone", "down", "githbu"], &Shifu.secret/1) ++
          Enum.map(["gone", "down", "githbu", "empty"], &Shifu.variable/1)

      session = session(context, opts, refs)
      change(not_found, fn -> {:error, :not_found} end)
      change(down, fn -> {:error, :unavailable} end)
      open_issue(session)

      assert_receive {:fetched, answers}

      assert answers == [
               error: {:secret_not_found, "gone"},
               error: {:secret_unavailable, "down"},
               error: {:unknown_secret, "githbu"},
               error: {:variable_not_found, "gone"},
               error: {:variable_unavailable, "down"},
               error: {:unknown_variable, "githbu"},
               error: {:variable_not_found, "empty"}
             ]

      finished({"main", 2})
      outcomes = for %{type: :call_finished, data: data} <- on_tape(context), do: data.value

      assert Enum.drop(outcomes, -1) == [
               :not_found,
               :unavailable,
               :unknown_secret,
               :not_found,
               :unavailable,
               :unknown_variable,
               :not_found
             ]
    end

    test "not configured", context do
      session = start(context, toolbox: reads([Shifu.secret("a"), Shifu.variable("a")]))
      open_issue(session)

      assert_receive {:fetched, [error: :not_configured, error: :not_configured]}
    end

    test "required and not configured, the start fails", context do
      assert Shifu.start_session(id: context.id, tape: context.storage, plugins: [Needs]) ==
               {:error, {:missing_tool, "read_secret", Needs}}
    end

    test "a source that calls what isn't there, the start fails", context do
      # What it calls is missing, such as the client of a vault.
      client = Function.capture(Missing.Client, :read, 1)
      calls = fn -> client.("made-up-argument") end

      token = Function.capture(Missing, :token, 0)

      for source <- [token, {Vault, vault(calls)}, {token, optional: true}] do
        log =
          capture_log(fn ->
            opts = [id: context.id, tape: context.storage]
            plugins = [{Secrets, secrets: %{"a" => source}}]
            assert {:error, crash} = Shifu.start_session([plugins: plugins] ++ opts)

            assert Exception.message(crash.reason) =~
                     ~s(not there: the secret "a", because Missing.)

            assert Exception.message(crash.reason) =~ "is undefined"
          end)

        refute log =~ "made-up-argument"
      end
    end

    test "a source that is gone while the Session runs counts as unavailable", context do
      vault = vault(gives("made-up"))
      session = session(context, [secrets: %{"a" => {Vault, vault}}], [Shifu.secret("a")])
      change(vault, Function.capture(Missing, :token, 0))

      log =
        capture_log(fn ->
          open_issue(session)
          assert_receive {:fetched, [error: {:secret_unavailable, "a"}]}
          finished({"main", 2})
        end)

      assert log =~ ~s(the source of the secret "a" broke: Missing.token/0 is undefined)
    end

    test "a source that breaks leaves its message neither in the log nor on the Tape", context do
      leak = "made-up-leak-7d31"
      linked = fn -> Task.await(Task.async(fn -> raise leak end)) end
      answers = [fn -> raise leak end, fn -> {:weird, leak} end, fn -> throw(leak) end]
      kinds = ["RuntimeError", "an answer it can't have", "throw"]

      for {answer, number} <- Enum.with_index(answers) do
        context = %{context | id: "#{context.id} #{number}"}
        context = %{context | tape: Tape.new(context.id, context.storage)}
        vault = vault(answer)
        on_exit(fn -> Shifu.close_session(context.id) end)

        log =
          capture_log(fn ->
            session = session(context, [secrets: %{"a" => {Vault, vault}}], [Shifu.secret("a")])
            open_issue(session)
            assert_receive {:fetched, [error: {:secret_unavailable, "a"}]}
            finished({"main", 2})
          end)

        assert log =~ ~s(the source of the secret "a" broke: #{Enum.at(kinds, number)}\n)
        refute log =~ leak
        {:ok, entries} = Tape.read(context.tape)
        refute inspect(entries) =~ leak
      end

      # What the source links to logs for itself, so only the Tape is looked at.
      context = %{context | id: "#{context.id} linked"}
      context = %{context | tape: Tape.new(context.id, context.storage)}
      on_exit(fn -> Shifu.close_session(context.id) end)
      session = session(context, [secrets: %{"a" => {Vault, vault(linked)}}], [Shifu.secret("a")])
      open_issue(session)
      assert_receive {:fetched, [error: {:secret_unavailable, "a"}]}
      finished({"main", 2})
      {:ok, entries} = Tape.read(context.tape)
      refute inspect(entries) =~ leak
    end

    test "a plugin that denies or holds the read is answered within a second", context do
      check = fn
        _session, %{data: %{args: %{name: "a"}}} -> {:deny, "not you"}
        _session, %{data: %{args: %{name: "b"}}} -> {:hold, "ask first"}
        _session, _entry -> :ok
      end

      opts = [secrets: %{"a" => {:env, @env}, "b" => {:env, @env}}]
      refs = [Shifu.secret("a"), Shifu.secret("b")]
      session = session(context, opts, refs, [{Guard, check_entry: check}])
      open_issue(session)

      assert_receive {:fetched, answers}, 1_000
      assert answers == [error: {:rejected, "not you"}, error: {:held, "ask first"}]
      finished({"main", 2})
      assert length(on_tape(context)) == 2
    end

    test "a stop while it reads cancels the read and the call that reads", context do
      vault = vault(gives("made-up"))
      session = session(context, [secrets: %{"a" => {Vault, vault}}], [], [Bridge])
      change(vault, hangs(self()))

      task = Task.async(fn -> Bridge.fetch(Shifu.thread(session), Shifu.secret("a")) end)
      assert_receive {:asked, asking}
      monitor = Process.monitor(asking)

      :ok = Shifu.stop(session, "s1", :run)

      assert Task.await(task) == {:error, :cancelled}
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
      assert %{outcome: :cancelled} = finished({"main", 2})
    end

    test "and so does a stop while a tool reads", context do
      vault = vault(gives("made-up"))
      session = session(context, [secrets: %{"a" => {Vault, vault}}], [Shifu.secret("a")])
      change(vault, hangs(self()))
      open_issue(session)
      assert_receive {:asked, asking}
      monitor = Process.monitor(asking)

      :ok = Shifu.stop(session, "s1", :run)

      assert %{outcome: :cancelled} = finished({"main", 2})
      assert %{outcome: :cancelled} = finished({"main", 3})
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
      refute_received {:fetched, _answers}
    end

    test "closing the Session ends the wait", context do
      vault = vault(gives("made-up"))
      session = session(context, [secrets: %{"a" => {Vault, vault}}], [])
      change(vault, hangs(self()))
      task = Task.async(fn -> Secrets.fetch(Shifu.thread(session), Shifu.secret("a")) end)
      assert_receive {:asked, _asking}

      :ok = Shifu.close_session(context.id)

      assert Task.await(task) == {:error, {:secret_unavailable, "a"}}
    end

    test "without the processes of the plugin", context do
      session = session(context, [secrets: %{"a" => {:env, @env}}], [Shifu.secret("a")])
      stop_keeper(context)
      assert_receive {:shifu, _id, {:notice, {:plugin_processes_stopped, Secrets}}}

      open_issue(session)

      assert_receive {:fetched, [error: {:secret_unavailable, "a"}]}
      # Nobody can say what to take out, so the outcome isn't written either.
      assert_receive {:shifu, _id, {:notice, {:plugin_crashed, %{plugin: Secrets}}}}
      refute_received {:shifu, _id, {:entry, %{type: :call_finished}}}
    end

    defp stop_keeper(context),
      do: Supervisor.stop(Names.whereis({:plugin_children, context.id, Secrets}))

    test "what else the Session answers is passed on", context do
      start(context, plugins: [{Secrets, secrets: %{"a" => {:env, @env}}}])
      :ok = Shifu.close_session(context.id)

      assert {:error, {:no_reply, _reason}} =
               Secrets.fetch(Shifu.thread(context.id), Shifu.secret("a"))
    end
  end

  describe "in the background" do
    test "a call reads there as well, and the Run doesn't wait", context do
      vault = vault(gives("made-up-slow"))
      loop = {Guard, propose: &finish/1}
      session = session(context, [secrets: %{"a" => {Vault, vault}}], [Shifu.secret("a")], [loop])
      change(vault, hangs(self()))

      open_issue(session, "c1", background: true)

      assert_receive {:asked, asking}
      assert_receive {:shifu, _id, {:entry, %{type: :run_finished}}}, 1_000
      send(asking, {:answer, {:ok, "made-up-slow"}})
      assert_receive {:fetched, [ok: "made-up-slow"]}

      read = Enum.find(on_tape(context), &match?(%{data: %{tool: "read_secret"}}, &1))
      assert read.data.background
    end

    test "a read moves along with the call that was moved while it read", context do
      vault = vault(gives("made-up-slow"))
      session = session(context, [secrets: %{"a" => {Vault, vault}}], [Shifu.secret("a")])
      change(vault, hangs(self()))
      open_issue(session)
      assert_receive {:asked, asking}

      :ok = Shifu.background(session, {"main", 2})

      assert_receive {:shifu, _id,
                      {:entry, %{type: :call_deferred, data: %{call_id: {"main", 3}}}}}

      send(asking, {:answer, {:ok, "made-up-slow"}})
      assert_receive {:fetched, [ok: "made-up-slow"]}
    end

    test "a process that a plugin brings reads with the name of the Session", context do
      session = session(context, [secrets: %{"a" => {:env, @env}}], [], [Bridge])

      assert Bridge.fetch(Shifu.thread(session), Shifu.secret("a")) == {:ok, @token}

      assert [%{data: %{tool: "read_secret", args: args}} | _rest] = on_tape(context)
      assert args == %{name: "a"}
    end
  end

  defp finish(%{run: nil}), do: :pass

  defp finish(session) do
    if Shifu.Plugin.busy?(session),
      do: :pass,
      else: {:ok, [Shifu.Plugin.run_finished()]}
  end

  # One of its own, without a Session.
  defp keeper(context) do
    opts = [name: {:global, {__MODULE__, context.id}}, thread: Shifu.thread(context.id), env: []]
    start_supervised!({Secrets.Keeper, opts})
  end

  describe "who waits" do
    test "keeps waiting while the Session is computed again", context do
      test = self()
      vault = vault(gives("made-up-slow"))
      session = session(context, [secrets: %{"a" => {Vault, vault}}], [])
      change(vault, hangs(test))

      task = Task.async(fn -> Secrets.fetch(Shifu.thread(session), Shifu.secret("a")) end)
      assert_receive {:asked, asking}
      :erlang.trace(task.pid, true, [:receive])

      Shifu.FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
        send(test, {:reading, self()})

        receive do
          :read -> :ok
        end
      end)

      Shifu.FaultyTape.break(context.faults, :append, :error)
      note = Shifu.Entry.custom_recorded("note", nil)
      assert Shifu.append(session, "n", note) == {:error, :broken}
      assert_receive {:reading, writer}
      assert_receive {:trace, _pid, :receive, {_tag, %{state: :storage_down}}}
      :erlang.trace(task.pid, false, [:receive])
      send(writer, :read)
      send(asking, {:answer, {:ok, "made-up-slow"}})

      assert Task.await(task) == {:ok, "made-up-slow"}
    end

    test "is the only one who gets the value", context do
      keeper = keeper(context)

      :ok = Secrets.Keeper.expect(keeper, :mine)
      :ok = deliver(keeper, :mine, "made-up")
      written(keeper, {"main", 2}, :ok)

      other =
        Task.async(fn ->
          {Secrets.Keeper.await(keeper, :mine), Secrets.Keeper.take(keeper, :mine)}
        end)

      assert Task.await(other) == {:gone, :none}
      assert {:ok, value} = Secrets.Keeper.take(keeper, :mine)
      assert value.() == "made-up"
      assert Secrets.Keeper.take(keeper, :mine) == :none
    end

    test "hears of the value once the read is on the Tape", context do
      keeper = keeper(context)
      :ok = Secrets.Keeper.expect(keeper, :mine)
      :ok = deliver(keeper, :mine, "made-up")
      assert Secrets.Keeper.await(keeper, :mine) == :pending
      assert Secrets.Keeper.take(keeper, :mine) == :pending
      # Of another read, and then of this one.
      written(keeper, {"main", 3}, :ok)
      assert Secrets.Keeper.await(keeper, :mine) == :pending
      written(keeper, {"main", 2}, :ok)
      assert {:ok, _value} = Secrets.Keeper.await(keeper, :mine)
      # There is nothing left to follow the Session for.
      assert :sys.get_state(keeper).follower == nil
    end

    test "hears of it as it is written", context do
      keeper = keeper(context)
      test = self()

      waiting =
        Task.async(fn ->
          :ok = Secrets.Keeper.expect(keeper, :mine)
          :ok = deliver(keeper, :mine, "made-up")
          send(test, :waits)

          answers = Stream.repeatedly(fn -> Secrets.Keeper.await(keeper, :mine) end)
          Enum.find(answers, &(&1 != :pending))
        end)

      assert_receive :waits
      await(fn -> :sys.get_state(keeper).waiting.mine.from != nil end)
      written(keeper, {"main", 2}, :ok)
      assert {:ok, _value} = Task.await(waiting)
    end

    for outcome <- [:cancelled, :unknown] do
      test "gets nothing from a read that ends as #{outcome}", context do
        keeper = keeper(context)
        :ok = Secrets.Keeper.expect(keeper, :mine)
        :ok = deliver(keeper, :mine, "made-up")
        written(keeper, {"main", 2}, unquote(outcome))
        assert Secrets.Keeper.take(keeper, :mine) == :none
      end
    end

    defp deliver(keeper, key, value),
      do: Secrets.Keeper.deliver(keeper, key, {"main", 2}, {:ok, fn -> value end}, nil)

    # As its follower says it.
    defp written(keeper, id, outcome) do
      entry = Entry.call_finished(id, outcome, nil)
      entry = Entry.put_position(entry, {"main", 4}, DateTime.utc_now())
      send(keeper, {:written, :sys.get_state(keeper).follower, entry})
    end

    test "is forgotten when gone", context do
      keeper = keeper(context)

      {pid, monitor} = spawn_monitor(fn -> Secrets.Keeper.expect(keeper, :mine) end)

      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
      await(fn -> :sys.get_state(keeper).waiting == %{} end)
      assert deliver(keeper, :mine, "made-up") == :ok
      assert %{waiting: waiting, follower: nil} = :sys.get_state(keeper)
      assert waiting == %{}
      # A tick for a wait that is over says nothing.
      send(keeper, {:tick, :mine, :over})
      assert :sys.get_state(keeper).waiting == %{}
    end

    test "nothing when the application reads by itself", context do
      session = session(context, [secrets: %{"a" => {:env, @env}}], [])

      :ok = Shifu.call(session, "read_secret", %{name: "a"}, id: "r1")

      assert %{outcome: :ok, value: "[secret:a]"} = finished({"main", 2})
      refute_on_tape(context, @token)
    end
  end
end
