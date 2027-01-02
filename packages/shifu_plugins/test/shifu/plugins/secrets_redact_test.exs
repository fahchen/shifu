defmodule Shifu.Plugins.SecretsRedactTest do
  use Shifu.SessionCase, async: false

  import ExUnit.CaptureLog

  alias Shifu.Entry
  alias Shifu.Kernel.Names
  alias Shifu.Plugins.Model.Native
  alias Shifu.Plugins.Secrets
  alias Shifu.Plugins.Secrets.Redaction
  alias Shifu.Tape

  @moduletag :tmp_dir

  # Scoped: named after this module, set once and read by these tests only.
  @env "SHIFU_SECRETS_REDACT_TEST_TOKEN"
  # Made up, and escaped differently by inspect, JSON and URLs.
  @token ~s(made up "token"\\ 9f\n/a+b?)
  @placeholder "[secret:github]"

  setup_all do
    System.put_env(@env, @token)
  end

  setup context do
    storage =
      {Shifu.FaultyTape, adapter: Shifu.Tape.Jsonl, dir: context.tmp_dir, faults: context.faults}

    %{storage: storage, tape: Tape.new(context.id, storage)}
  end

  # A source that does what the Agent behind the key says.
  defmodule Vault do
    @behaviour Shifu.Plugins.Secrets.Source

    @impl Shifu.Plugins.Secrets.Source
    def fetch(session), do: Elixir.Agent.get(session, & &1).()
  end

  defmodule Scripted do
    use Shifu.Scripted, only: [:propose, :prepare_entry, :check_entry]
  end

  defp secrets(opts \\ []),
    do: {Secrets, Keyword.merge([secrets: %{"github" => {:env, @env}}], opts)}

  defp session(context, toolbox, opts \\ []) do
    plugins = [Keyword.get(opts, :secrets, secrets()) | Keyword.get(opts, :more, [])]
    session = start(context, plugins: plugins, toolbox: toolbox)
    :ok = Shifu.subscribe(session)
    session
  end

  defp tool(fun), do: [run: fn args, context -> fun.(args, context) end]

  # Reads, and returns what `result` makes of the value.
  defp reading(result, name \\ "github") do
    tool(fn _args, context ->
      {:ok, value} = Secrets.fetch(context, Secrets.secret(name))
      result.(value)
    end)
  end

  # Writes the value without reading it.
  defp saying(value), do: tool(fn _args, _context -> {:ok, value} end)

  # Reads, says so, and returns the value once it is told to.
  defp holding(test) do
    reading(fn value ->
      send(test, {:holding, self()})

      receive do
        :go_on -> {:ok, value}
      end
    end)
  end

  defp call(session, tool, id, opts \\ []),
    do: :ok = push_and_wait(session, {:call, tool, %{}}, [id: id] ++ opts)

  defp result_of(context, id) do
    call =
      await(fn ->
        Enum.find_value(on_tape(context), fn
          %{data: %{source: {:app, ^id}}} = entry -> Entry.position(entry)
          _other -> nil
        end)
      end)

    await(fn ->
      Enum.find_value(on_tape(context), fn
        %{type: :call_finished, data: %{call_id: ^call} = data} -> data
        _other -> nil
      end)
    end)
  end

  # Without the lists of plugins, see `entries/1`.
  defp on_tape(context) do
    {:ok, %{"main" => entries}} = Tape.read(context.tape)
    Enum.reject(entries, &(&1.type == :plugins_changed))
  end

  defp run_over(session), do: await(fn -> match?(%{run: nil}, Shifu.status(session)) end)

  defp keeper(context), do: Names.whereis({:child, context.id, Secrets})

  defp kept(context), do: :sys.get_state(keeper(context)).kept

  # As it is, and as the entries and the lines of the file print it.
  defp refute_on_tape(context, value) do
    [file] = Path.wildcard(Path.join(context.tmp_dir, "*/*.jsonl"))
    raw = File.read!(file)
    entries = on_tape(context)

    refute inspect(entries, limit: :infinity, printable_limit: :infinity) =~ value
    refute raw =~ value
    refute_within(entries, value)
  end

  defp refute_within(text, value) when is_binary(text), do: refute(text =~ value)
  defp refute_within([head | tail], value), do: Enum.each([head, tail], &refute_within(&1, value))
  defp refute_within(%_struct{} = term, value), do: refute_within(Map.from_struct(term), value)
  defp refute_within(%{} = map, value), do: refute_within(Map.to_list(map), value)

  defp refute_within(tuple, value) when is_tuple(tuple),
    do: refute_within(Tuple.to_list(tuple), value)

  defp refute_within(_other, _value), do: :ok

  describe "redaction" do
    test "takes a read secret out of results, errors, assigns, custom entries and meta",
         context do
      added = fn
        _session, %{type: :call_finished, data: %{outcome: :ok}} = entry ->
          {entry, [Shifu.Plugin.custom("seen", @token, meta: %{note: @token})]}

        _session, entry ->
          entry
      end

      toolbox = %{
        "ok" => reading(&{:ok, %{"used" => &1}, assigns: %{token: &1}}),
        "error" => reading(&{:error, {:refused, &1}}),
        "raise" => reading(&raise("no " <> &1)),
        "hold" => holding(self())
      }

      session = session(context, toolbox, more: [{Scripted, prepare_entry: added}])
      call(session, "hold", "c0", background: true)
      assert_receive {:holding, held}

      for tool <- ["ok", "error", "raise"] do
        call(session, tool, tool, meta: %{from: @token})
        result_of(context, tool)
      end

      :ok = say_inside(session, "m1", "the token is " <> @token, %{raw: @token})

      :ok =
        Shifu.append(session, "a1", Entry.custom_recorded("note", [@token], meta: %{m: @token}))

      :ok = Shifu.assign(session, :pasted, {@token})
      :ok = push_and_wait(session, {:call, "ok", %{"token" => @token}}, id: "args")
      result_of(context, "args")
      send(held, :go_on)
      result_of(context, "c0")

      assert result_of(context, "ok").value == %{"used" => @placeholder}
      assert result_of(context, "error").value == {:refused, @placeholder}
      assert {:exit, text} = result_of(context, "raise").value
      assert text =~ "no " <> @placeholder
      assert Shifu.status(session).assigns.token == @placeholder
      assert Shifu.status(session).assigns.pasted == {@placeholder}
      refute_on_tape(context, "made up")

      entries = on_tape(context)
      assert Enum.any?(entries, &match?(%{type: :input_received}, &1))

      assert %{data: %{args: %{"token" => @placeholder}}} =
               Enum.find(entries, &match?(%{data: %{source: {:app, "args"}}}, &1))

      assert %{data: %{data: @placeholder, meta: %{note: @placeholder}}} =
               Enum.find(entries, &match?(%{data: %{name: "seen"}}, &1))
    end

    test "also as inspect, JSON and URLs have the value", context do
      forms = [
        @token,
        inspect(@token),
        JSON.encode!(%{token: @token}),
        URI.encode(@token),
        URI.encode_www_form(@token)
      ]

      session = session(context, %{"say" => reading(fn _value -> {:ok, forms} end)})
      call(session, "say", "c1")

      assert result_of(context, "c1").value == [
               @placeholder,
               ~s("#{@placeholder}"),
               ~s({"token":"#{@placeholder}"}),
               @placeholder,
               @placeholder
             ]

      for form <- forms, do: refute_on_tape(context, String.trim(form, ~s(")))
    end

    defmodule Echoes do
      @behaviour Shifu.Plugins.Model.Provider

      @impl Shifu.Plugins.Model.Provider
      def init(opts), do: System.fetch_env!(opts[:env])

      @impl Shifu.Plugins.Model.Provider
      def request(_request, _emit, text) do
        answer = %{text: "it is " <> text, tools: [], reasoning: text}
        {:ok, Native.put(answer, :test, [%{"said" => text}])}
      end
    end

    test "of the answer of the model, which isn't refused for it", context do
      model = {Shifu.Plugins.Model, retry_delay: 0, provider: {Echoes, env: @env}}
      session = session(context, %{"hold" => holding(self())}, more: [model])
      call(session, "hold", "c1", background: true)
      assert_receive {:holding, held}

      :ok = push_and_wait(session, {:call, "model", %{}}, id: "r1")

      assert %{outcome: :ok, value: value} = result_of(context, "r1")
      assert value == %{text: "it is " <> @placeholder, tools: [], reasoning: @placeholder}
      send(held, :go_on)
      result_of(context, "c1")
      refute_on_tape(context, "made up")
    end

    test "before the plugins behind it get to see an entry", context do
      test = self()

      sees = fn _session, entry ->
        send(test, {:prepares, entry})
        entry
      end

      toolbox = %{"use" => reading(&{:ok, &1})}
      session = session(context, toolbox, more: [{Scripted, prepare_entry: sees}])
      call(session, "use", "c1")
      result_of(context, "c1")

      assert_received {:prepares, %{type: :call_finished, data: %{value: @placeholder}}}
      {:messages, messages} = Process.info(self(), :messages)
      refute inspect(messages) =~ "made up"
    end

    test "takes nothing that no read got, and drops it once the line is idle", context do
      loop = {Scripted, propose: fn _session -> :pass end}
      toolbox = %{"say" => saying(@token), "use" => reading(&{:ok, &1})}
      session = session(context, toolbox, more: [loop])

      call(session, "say", "before")
      assert result_of(context, "before").value == @token
      run_over(session)
      # Nobody asked for the value, so nothing follows the Session.
      assert :sys.get_state(keeper(context)).follower == nil

      call(session, "use", "c1")
      assert result_of(context, "c1").value == @placeholder
      run_over(session)
      await(fn -> kept(context) == %{} end)
      # Nothing is sent to the process any more.
      assert :sys.get_state(keeper(context)).follower == nil

      call(session, "say", "after")
      assert result_of(context, "after").value == @token
    end

    test "goes on in the Runs that follow until the line is idle", context do
      # The first Run reads. In the second the model says what it has got, which nobody read
      # in that one.
      model = fn _args, %{session: session} ->
        tools = if session.number < 5, do: [%{name: "use", args: %{}}], else: []
        {:ok, %{text: @token, tools: tools}}
      end

      toolbox = %{"model" => [run: model], "use" => reading(fn _value -> {:ok, "read"} end)}
      session = session(context, toolbox, more: [Shifu.Plugins.DefaultLoop])
      :ok = send_and_wait(session, "m1", "go")
      await_idle(context)

      texts = for %{data: %{value: %{text: text}}} <- on_tape(context), do: text
      assert texts == [@token, @placeholder]
      fresh = for %{type: :run_started, data: %{fresh: fresh?}} <- on_tape(context), do: fresh?
      assert fresh == [true, false]
      await(fn -> kept(context) == %{} end)

      # Between two inputs nobody keeps it, and the next Run knows nothing of the read.
      :ok = send_and_wait(session, "m2", @token)
      await_idle(context)
      assert List.last(Shifu.status(session).assigns.messages).content.text == @token
    end

    test "goes on for a call in the background until it has its outcome", context do
      loop = {Scripted, propose: fn _session -> :pass end}
      toolbox = %{"hold" => holding(self()), "say" => saying(@token)}
      session = session(context, toolbox, more: [loop])
      call(session, "hold", "c1", background: true)
      assert_receive {:holding, held}
      run_over(session)

      call(session, "say", "meanwhile")
      assert result_of(context, "meanwhile").value == @placeholder
      run_over(session)
      assert map_size(kept(context)) == 1

      send(held, :go_on)
      assert result_of(context, "c1").value == @placeholder
      # No Run is open for it, so the result is the last there is.
      await(fn -> kept(context) == %{} end)

      call(session, "say", "after")
      assert result_of(context, "after").value == @token
    end

    test "a read follows its call into the foreground and counts until idle", context do
      test = self()
      loop = {Scripted, propose: fn _session -> :pass end}

      other =
        tool(fn _args, _context ->
          send(test, {:other, self()})
          receive do: (:go_on -> :ok)
        end)

      toolbox = %{"hold" => holding(test), "other" => other, "say" => saying(@token)}
      session = session(context, toolbox, more: [loop])
      call(session, "hold", "c1", background: true)
      assert_receive {:holding, held}
      run_over(session)
      [{id, _call}] = Map.to_list(Shifu.status(session).calls)

      call(session, "other", "c2")
      assert_receive {:other, other}
      :ok = Shifu.foreground(session, id)
      send(held, :go_on)
      assert result_of(context, "c1").value == @placeholder

      call(session, "say", "meanwhile")
      assert result_of(context, "meanwhile").value == @placeholder
      assert map_size(kept(context)) == 1

      send(other, :go_on)
      run_over(session)
      await(fn -> kept(context) == %{} end)

      call(session, "say", "after")
      assert result_of(context, "after").value == @token
    end

    test "also for a call that is moved there after it has read", context do
      loop = {Scripted, propose: fn _session -> :pass end}
      session = session(context, %{"hold" => holding(self())}, more: [loop])
      call(session, "hold", "c1")
      assert_receive {:holding, held}

      :ok = Shifu.background(session, {"main", 3})
      run_over(session)
      assert map_size(kept(context)) == 1

      send(held, :go_on)
      assert result_of(context, "c1").value == @placeholder
    end

    test "of the old and the new value of a secret that changed on the way", context do
      value = start_supervised!({Elixir.Agent, fn -> "made-up-old-value" end}, id: make_ref())
      opts = [secrets: %{"github" => {Vault, fetcher(value)}}]

      twice =
        tool(fn _args, context ->
          {:ok, old} = Secrets.fetch(context, Secrets.secret("github"))
          Elixir.Agent.update(value, fn _old -> "made-up-new-value" end)
          {:ok, new} = Secrets.fetch(context, Secrets.secret("github"))
          {:ok, [old, new]}
        end)

      session = session(context, %{"twice" => twice}, secrets: {Secrets, opts})
      call(session, "twice", "c1")

      assert result_of(context, "c1").value == [@placeholder, @placeholder]
      refute_on_tape(context, "made-up-")
    end

    # A source that gives what the Agent has right now.
    defp fetcher(value) do
      start_supervised!({Elixir.Agent, fn -> fn -> {:ok, Elixir.Agent.get(value, & &1)} end end},
        id: make_ref()
      )
    end

    test "of a short secret comes with a warning that has the name only", context do
      short = "made7by"
      value = start_supervised!({Elixir.Agent, fn -> short end}, id: make_ref())

      opts = [secrets: %{"pin" => {Vault, fetcher(value)}}]
      toolbox = %{"use" => reading(&{:ok, "pin is " <> &1}, "pin")}

      {session, log} =
        with_log(fn -> session(context, toolbox, secrets: {Secrets, opts}) end)

      assert log =~ ~s(the secret "pin" is shorter than 8 bytes)
      refute log =~ short

      log =
        capture_log(fn ->
          call(session, "use", "c1")
          assert result_of(context, "c1").value == "pin is [secret:pin]"
        end)

      assert log =~ ~s(the secret "pin" is shorter than 8 bytes)
      refute log =~ short
    end

    test "warns as well when a secret got short since the start", context do
      value = start_supervised!({Elixir.Agent, fn -> "long-enough-at-first" end}, id: make_ref())
      opts = [secrets: %{"pin" => {Vault, fetcher(value)}}]
      toolbox = %{"use" => reading(&{:ok, &1}, "pin")}

      {session, log} =
        with_log(fn -> session(context, toolbox, secrets: {Secrets, opts}) end)

      # Other tests run meanwhile, and they warn about secrets of their own.
      refute log =~ ~s(the secret "pin" is shorter)
      Elixir.Agent.update(value, fn _long -> "q7z-k9x" end)

      log =
        capture_log(fn ->
          call(session, "use", "c1")
          assert result_of(context, "c1").value == "[secret:pin]"
        end)

      assert log =~ ~s(the secret "pin" is shorter than 8 bytes)
      refute log =~ "q7z-k9x"
    end

    test "leaves the arguments of the reads, so a short secret can be read", context do
      opts = [secrets: %{"hub" => {Vault, constant("hub")}}]

      twice =
        tool(fn _args, context ->
          {:ok, "hub"} = Secrets.fetch(context, Secrets.secret("hub"))
          {:ok, "hub"} = Secrets.fetch(context, Secrets.secret("hub"))
          {:ok, "done"}
        end)

      session = session(context, %{"twice" => twice}, secrets: {Secrets, opts})
      call(session, "twice", "c1")

      assert result_of(context, "c1").value == "done"
      reads = for %{data: %{tool: "read_secret", args: args}} <- on_tape(context), do: args.name
      assert reads == ["hub", "hub"]
    end

    defp constant(value) do
      start_supervised!({Elixir.Agent, fn -> fn -> {:ok, value} end end}, id: make_ref())
    end

    test "can be turned off, and the read still has no value", context do
      toolbox = %{"use" => reading(&{:ok, &1}), "say" => saying("fine")}
      session = session(context, toolbox, secrets: secrets(redact: false))
      call(session, "use", "c1")

      assert result_of(context, "c1").value == @token
      assert kept(context) == %{}

      assert [_run, _request, _read, %{data: %{value: @placeholder}} | _rest] = on_tape(context)
    end

    test "has to be true or false", context do
      assert {:error, %Shifu.PluginCrash{reason: %ArgumentError{message: message}}} =
               Shifu.start_session(
                 id: context.id,
                 tape: context.storage,
                 plugins: [secrets(redact: :yes)]
               )

      assert message == "invalid value for :redact option: expected boolean"
    end
  end

  describe "the process that keeps the values" do
    test "shows none in its status, nor in the log when it breaks", context do
      session = session(context, %{"hold" => holding(self())})
      call(session, "hold", "c1")
      assert_receive {:holding, _held}
      keeper = keeper(context)

      assert [{_name, value}] = Secrets.Keeper.values(keeper, {:all, "main"})
      assert value.() == @token

      for shown <- [:sys.get_status(keeper), :sys.get_state(keeper)] do
        refute inspect(shown, limit: :infinity, printable_limit: :infinity) =~ "made up"
      end

      monitor = Process.monitor(keeper)

      log =
        capture_log(fn ->
          catch_exit(GenServer.call(keeper, :nothing_it_knows))
          assert_receive {:DOWN, ^monitor, :process, ^keeper, _reason}
          await(fn -> keeper(context) != nil end)
        end)

      assert log =~ "terminating"
      refute log =~ "made up"
    end

    test "holds back what a Run with a secret writes once it is gone", context do
      session = session(context, %{"hold" => holding(self()), "say" => saying("fine")})
      call(session, "hold", "c1")
      assert_receive {:holding, held}
      :ok = Supervisor.stop(Names.whereis({:plugin_children, context.id, Secrets}))
      assert_receive {:shifu, _id, {:notice, {:plugin_processes_stopped, Secrets}}}
      before = on_tape(context)

      send(held, :go_on)
      assert_receive {:shifu, _id, {:notice, {:plugin_crashed, %{plugin: Secrets}}}}
      {:ok, waiting} = Shifu.push(session, {:call, "say", %{}}, id: "c2")
      assert %{queue: 1} = Shifu.status(session)
      _state = more_tries(context, 4)
      assert Shifu.await_reply(waiting, 0) == {:error, :timeout}
      assert on_tape(context) == before

      # A stop asks no plugin, and what the Run has read goes with it.
      :ok = Shifu.stop(session, "s1", :run)
      assert_receive {:shifu, _id, {:notice, {:plugin_crashed, %{plugin: Secrets}}}}
      _state = more_tries(context)
      assert {:error, %Shifu.PluginCrash{plugin: Secrets}} = Shifu.await_reply(waiting)
      refute_on_tape(context, "made up")
    end

    test "stops with the Session and records the lost call", context do
      session = session(context, %{"hold" => holding(self())})
      call(session, "hold", "c1")
      assert_receive {:holding, held}
      before = on_tape(context)
      monitor = Process.monitor(held)

      :ok = Shifu.close_session(context.id)

      assert_receive {:DOWN, ^monitor, :process, ^held, _reason}
      # The kernel only says that it was cut off.
      assert [%{data: %{outcome: :unknown, value: :lost}}, %{type: :session_closed}] =
               on_tape(context) -- before

      refute_on_tape(context, "made up")
    end

    test "gives a value once the read is written even if the follower is late", context do
      session = session(context, %{"hold" => holding(self())})
      call(session, "hold", "c1", background: true)
      assert_receive {:holding, _held}
      %{follower: follower} = :sys.get_state(keeper(context))
      :ok = :sys.suspend(follower)

      try do
        reading =
          Task.async(fn -> Secrets.fetch(Shifu.thread(session), Secrets.secret("github")) end)

        assert Task.await(reading) == {:ok, @token}

        reads = for %{data: %{value: @placeholder}} = entry <- on_tape(context), do: entry
        assert length(reads) == 2
      after
        :ok = :sys.resume(follower)
      end
    end

    defp alone(context) do
      name = {:global, {__MODULE__, context.id}}
      opts = [name: name, thread: Shifu.thread(context.id), env: []]
      start_supervised!({Secrets.Keeper, opts})
    end

    defp kept_by(keeper), do: :sys.get_state(keeper).kept

    defp written(line, number, entry),
      do: Entry.put_position(entry, {line, number}, DateTime.utc_now())

    defp read_at(keeper, id, holder \\ nil) do
      kept = %{
        name: "a",
        value: fn -> "made-up" end,
        holder: holder,
        background?: holder != nil
      }

      Secrets.Keeper.deliver(keeper, :nobody, id, {:ok, kept.value}, kept)
    end

    test "asks again for what it has heard of before a read got to it", context do
      keeper = alone(context)
      # There is no Session, so the follower tries again.
      :ok = read_at(keeper, {"main", 5})
      %{follower: first, seen: %{"main" => 4}} = :sys.get_state(keeper)
      :erlang.trace(first, true, [:receive])
      assert_receive {:trace, ^first, :receive, :subscribe}

      entry = written("main", 9, Entry.run_started(:call, true))
      send(first, {:shifu, context.id, {:notice, :something}})
      send(first, {:shifu, context.id, {:entry, %{entry | number: 3}}})
      await(fn -> :sys.get_state(keeper).seen == %{"main" => 3} end)
      send(first, {:shifu, context.id, {:entry, %{entry | type: :custom_recorded}}})
      await(fn -> :sys.get_state(keeper).seen == %{"main" => 9} end)

      # Again from the first read that is kept.
      :ok = read_at(keeper, {"main", 7})
      assert %{follower: second, seen: %{"main" => 4} = seen} = :sys.get_state(keeper)
      assert second != first
      :ok = read_at(keeper, {"main", 8})
      assert %{follower: ^second, seen: ^seen} = :sys.get_state(keeper)

      # What a follower that was stopped has sent counts for nothing.
      send(keeper, {:written, first, entry})
      assert Map.keys(kept_by(keeper)) == [{"main", 5}, {"main", 7}, {"main", 8}]
      send(second, {:shifu, context.id, {:entry, entry}})
      await(fn -> kept_by(keeper) == %{} end)
      assert %{follower: nil, seen: seen} = :sys.get_state(keeper)
      assert seen == %{}
    end

    test "drops nothing for what a fork writes of the line it goes on from", context do
      keeper = alone(context)
      # Two calls in the background read, one of them on a fork.
      :ok = read_at(keeper, {"main", 5}, {"main", 4})
      :ok = read_at(keeper, {"6", 7}, {"6", 6})

      # Another fork cancels what is open where it goes on from.
      forked = Entry.call_finished({"main", 4}, :cancelled, :forked)
      forked_run = Entry.run_started(:model, true)
      tell(keeper, "8", [Entry.fork_started({"main", 8}), forked, forked_run])
      assert Map.keys(kept_by(keeper)) == [{"6", 7}, {"main", 5}]

      tell(keeper, "main", 9, Entry.run_started(:call, true))
      assert Map.keys(kept_by(keeper)) == [{"6", 7}, {"main", 5}]
      tell(keeper, "main", 10, Entry.call_finished({"main", 4}, :ok, "done"))
      assert Map.keys(kept_by(keeper)) == [{"6", 7}]
      tell(keeper, "6", 8, Entry.call_finished({"6", 6}, :ok, "done"))
      assert kept_by(keeper) == %{}
    end

    test "drops what a line has read once that one is idle", context do
      keeper = alone(context)
      for id <- [{"main", 5}, {"main", 8}, {"6", 7}], do: :ok = read_at(keeper, id)
      :ok = read_at(keeper, {"main", 6}, {"main", 4})
      %{follower: follower} = :sys.get_state(keeper)
      left = fn -> Map.keys(kept_by(keeper)) end

      # Nothing was heard of the read at 8 yet, so it came after that.
      note = written("main", 7, Entry.custom_recorded("note", nil))
      send(follower, {:shifu, context.id, {:entry, note}})
      send(follower, {:shifu, context.id, {:notice, {:idle, "main"}}})
      await(fn -> left.() == [{"6", 7}, {"main", 6}, {"main", 8}] end)

      send(follower, {:shifu, context.id, {:entry, %{note | line: "6", number: 8}}})
      send(follower, {:shifu, context.id, {:fork, "6", {:idle, "6"}}})
      await(fn -> left.() == [{"main", 6}, {"main", 8}] end)

      # From a follower that was stopped.
      send(keeper, {:idle, self(), "main"})
      assert left.() == [{"main", 6}, {"main", 8}]
    end

    defp tell(keeper, line, entries) do
      for {entry, number} <- Enum.with_index(entries, 1), do: tell(keeper, line, number, entry)
    end

    # As its follower does. What it says next has gone through that.
    defp tell(keeper, line, number, entry) do
      %{follower: follower} = :sys.get_state(keeper)
      send(keeper, {:written, follower, written(line, number, entry)})
    end
  end

  describe "outside of entries" do
    test "redact/2 takes what is kept out of a piece of output", context do
      piece =
        tool(fn _args, context ->
          context.emit.(Secrets.redact(context, "nothing read"))
          {:ok, value} = Secrets.fetch(context, Secrets.secret("github"))
          context.emit.(Secrets.redact(context, "line with " <> value))
          {:ok, "done"}
        end)

      session = session(context, %{"stream" => piece})
      call(session, "stream", "c1")

      assert_receive {:shifu, _id, {:notice, {:output, {"main", 3}, "nothing read"}}}

      assert_receive {:shifu, _id,
                      {:notice, {:output, {"main", 3}, "line with " <> @placeholder}}}
    end

    test "hidden_env/1 keeps the variables of secrets from a command", context do
      test = self()

      run =
        tool(fn _args, context ->
          hidden = Secrets.hidden_env(context)
          send(test, {:hidden, hidden, System.cmd("env", [], env: hidden)})
          {:ok, "done"}
        end)

      opts = [
        secrets: %{"github" => {:env, @env}, "other" => {Vault, constant("x")}},
        redact: false
      ]

      session = session(context, %{"run" => run}, secrets: {Secrets, opts})
      call(session, "run", "c1")

      assert_receive {:hidden, hidden, {output, 0}}
      assert hidden == [{@env, nil}]
      refute output =~ @env
    end
  end

  describe "in a term" do
    test "the longest of the values wins, and nothing is left of two that overlap" do
      secrets = [{"short", "bcd"}, {"long", "abcdef"}, {"next", "defghi"}, {"word", "secret"}]

      assert Redaction.redact("abcdef bcd", secrets) == "[secret:long] [secret:short]"
      assert Redaction.redact("<abcdefghi>", secrets) == "<[secret:long]>"
      assert Redaction.redact("bcdbcd", secrets) == "[secret:short][secret:short]"
      assert Redaction.redact("aaa!", [{"a", "aa"}]) == "[secret:a]!"
      assert Redaction.redact("bcd", secrets) == "[secret:short]"
    end

    test "keys, tuples, structs and lists that end in something else are looked into" do
      secrets = [{"a", "made-up"}]
      at = ~U[2026-01-01 00:00:00Z]

      term = %{
        "made-up" => {2, :ok, [~c"made-up" | "made-up"]},
        :at => at,
        :error => %RuntimeError{message: "made-up"},
        :set => MapSet.new(["made-up"])
      }

      assert Redaction.redact(term, secrets) == %{
               "[secret:a]" => {2, :ok, [~c"made-up" | "[secret:a]"]},
               :at => at,
               :error => %RuntimeError{message: "[secret:a]"},
               :set => MapSet.new(["[secret:a]"])
             }

      assert Redaction.redact(<<1::3>>, secrets) == <<1::3>>
    end

    test "a value that is no text is found as it is and as it is printed" do
      secrets = [{"key", <<0, 255, 1, 2, 3, 4, 5, 6>>}]
      value = <<0, 255, 1, 2, 3, 4, 5, 6>>

      assert Redaction.redact([value, inspect(value)], secrets) ==
               ["[secret:key]", "[secret:key]"]
    end
  end
end
