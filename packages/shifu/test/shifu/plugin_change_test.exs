defmodule Shifu.PluginChangeTest do
  @moduledoc "The list of plugins on the Tape: changes while the Session runs."

  use Shifu.SessionCase, async: true

  import Shifu.Listed

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Held
  alias Shifu.Kernel.LinePlugins
  alias Shifu.Listed.Counter
  alias Shifu.PluginCrash
  alias Shifu.Plugins.Secrets
  alias Shifu.Tool
  alias Shifu.Toolbox

  defmodule Step do
    use Shifu.Scripted
  end

  # Brings the parts that its option returns.
  defmodule Brings do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(thread, opts), do: opts[:parts].(thread)
  end

  defmodule Needs do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, _opts), do: %{required_tools: ["read_secret"]}
  end

  defp running(context, plugins) do
    {:ok, session} = open(context, plugins: plugins)
    session
  end

  defp changed(context, result) do
    assert result == :ok
    _state = rest(context)
    await(fn -> Shifu.Listed.caught_up?(Shifu.thread(context.id)) end)
    :ok
  end

  # A tool that tells the test when it runs, and waits for what to return.
  defp waits(test \\ self()) do
    fn _args, context ->
      send(test, {:running, context.call_id, self()})
      receive(do: ({:return, value} -> {:ok, value}))
    end
  end

  defp toolbox(tools, as \\ nil), do: {Toolbox, [tools: tools] ++ if(as, do: [as: as], else: [])}

  describe "a change that works" do
    test "adds, updates and removes, with the state of a start with that list", context do
      session = running(context, [Counter])
      :ok = send_and_wait(session, "m1", "hi")

      changed(context, Shifu.add_plugin(session, {Counter, as: :a, step: 10}, before: Counter))
      assert lists(context) == [[Counter], [{Counter, :a}, Counter]]
      # The one that comes later has the last word.
      assert Shifu.status(session).assigns == %{counted: 1}

      changed(context, Shifu.update_plugin(session, Counter, step: 4))
      assert Shifu.status(session).assigns == %{counted: 4}

      :ok = send_and_wait(session, "m2", "hi")
      assert Shifu.status(session).assigns == %{counted: 8}

      changed(context, Shifu.update_plugin(session, {Counter, :a}, step: 2))
      changed(context, Shifu.remove_plugin(session, Counter))
      assert List.last(lists(context)) == [{Counter, :a}]
      :ok = send_and_wait(session, "m3", "hi")
      assert Shifu.status(session).assigns == %{counted: 6}

      await_idle(context)
      status = Shifu.status(session)
      :ok = Shifu.close_session(context.id)
      {:ok, session} = open(context)
      assert Shifu.status(session) == status
    end

    test "is made one after the other", context do
      session = running(context, [])

      results =
        [:a, :b, :c, :d, :e]
        |> Enum.map(&Task.async(fn -> Shifu.add_plugin(session, {Counter, as: &1}) end))
        |> Task.await_many()

      assert results == List.duplicate(:ok, 5)
      assert length(List.last(lists(context))) == 5
    end

    test "waits for the Tape to be written", context do
      test = self()
      session = running(context, [])
      _state = rest(context)

      FaultyTape.break(context.faults, :append, fn _id, _line, _expected, _entries, _opts ->
        send(test, {:writing, self()})
        receive(do: (:go_on -> :ok))
      end)

      adding = Task.async(fn -> Shifu.add_plugin(session, Counter) end)
      assert_receive {:writing, writer}
      assert Task.yield(adding, 20) == nil
      send(writer, :go_on)
      assert Task.await(adding) == :ok
    end

    test "leaves calls that run, and a new tool is there for the next", context do
      session = running(context, [Held.name(toolbox(%{"a" => [run: waits()]}))])
      :ok = push_and_wait(session, {:call, "a", %{}}, id: "1")
      assert_receive {:running, _id, a}

      echo = toolbox(%{"b" => [run: &__MODULE__.echo/2]}, :more)
      changed(context, Shifu.add_plugin(session, echo))
      :ok = push_and_wait(session, {:call, "b", %{}}, id: "2")
      send(a, {:return, "done"})

      await(fn -> Enum.count(types(context), &(&1 == :call_finished)) == 2 end)
    end
  end

  def echo(args, _context), do: {:ok, args}

  describe "a change that doesn't work" do
    test "says why, writes nothing and leaves the list in use", context do
      tools = %{"a" => [run: &__MODULE__.echo/2]}
      session = running(context, [toolbox(tools), Counter])
      :ok = send_and_wait(session, "m1", "hi")

      assert Shifu.add_plugin(session, Counter) == {:error, {:duplicate_plugin, Counter}}

      assert {:error, {:duplicate_tool, "a", [Toolbox, {Toolbox, :b}]}} =
               Shifu.add_plugin(session, toolbox(tools, :b))

      assert Shifu.add_plugin(session, Needs) ==
               {:error, {:missing_tool, "read_secret", Needs}}

      oops = fn _thread -> raise "oops" end

      assert {:error, %PluginCrash{plugin: Brings, callback: :init}} =
               Shifu.add_plugin(session, Held.name({Brings, parts: oops}))

      assert Shifu.add_plugin(session, {Brings, parts: fn _thread -> %{} end}) ==
               {:error, {:unstorable_option, Brings, :parts}}

      missing = {:error, {:no_such_plugin, Needs}}
      assert Shifu.add_plugin(session, {Counter, as: :x}, before: Needs) == missing
      assert Shifu.update_plugin(session, Needs, []) == missing
      assert Shifu.remove_plugin(session, Needs) == missing

      assert Shifu.update_plugin(session, Counter, as: :x) ==
               {:error, {:invalid_option, Counter, {:as, :x}}}

      assert lists(context) == [[Toolbox, Counter]]
      assert :ok = push_and_wait(session, {:call, "a", %{}}, id: "1")
      :ok = send_and_wait(session, "m2", "hi")
      assert Shifu.status(session).assigns == %{counted: 2}
    end

    test "says so if the Tape can't be written", context do
      session = running(context, [])
      _state = rest(context)
      FaultyTape.break(context.faults, :append, :error)

      assert Shifu.add_plugin(session, Counter) == {:error, :not_written}
      _state = rest(context)
      changed(context, Shifu.add_plugin(session, Counter))
      assert lists(context) == [[], [Counter]]
    end

    test "is there all the same if only the answer of the write got lost", context do
      session = running(context, [])
      _state = rest(context)
      FaultyTape.break(context.faults, :append, :lost_answer)

      assert Shifu.add_plugin(session, Counter) == :ok
      assert lists(context) == [[], [Counter]]
    end

    test "while the Tape can't be read is refused", context do
      session = running(context, [])
      _state = rest(context)

      for _time <- 1..3, do: FaultyTape.break(context.faults, :read, :error)
      FaultyTape.break(context.faults, :append, :error)
      assert {:error, _reason} = send_and_wait(session, "m1", "hi")
      assert Shifu.add_plugin(session, Counter) == {:error, :storage_down}
      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      assert lists(context) == [[]]
    end
  end

  describe "a plugin that is taken out" do
    test "stays while one of its tools runs, and its processes end once it is gone", context do
      test = self()

      parts = fn thread ->
        send(test, :init)

        %{
          tools: [%Tool{name: "slow", run: waits(test), input_schema: %{}, output_schema: %{}}],
          children: [
            %{id: :keep, start: {Agent, :start_link, [Map, :new, [], [name: name(thread)]]}}
          ]
        }
      end

      session = running(context, [Held.name({Brings, parts: parts})])
      await(fn -> match?(%{plugins: %{Brings => :running}}, Shifu.status(session)) end)
      child = session |> Shifu.thread() |> name() |> GenServer.whereis()
      :ok = push_and_wait(session, {:call, "slow", %{}}, id: "1")
      assert_receive {:running, id, tool}

      assert Shifu.remove_plugin(session, Brings) == {:error, :busy}
      assert lists(context) == [[Brings]]
      send(tool, {:return, "done"})
      await_idle(context)

      assert %{data: %{call_id: ^id, outcome: :ok, value: "done"}} =
               Enum.find(entries(context), &(&1.type == :call_finished))

      monitor = Process.monitor(child)
      changed(context, Shifu.remove_plugin(session, Brings))
      assert_receive {:DOWN, ^monitor, :process, ^child, _reason}
      assert push_and_wait(session, {:call, "slow", %{}}, id: "2") == {:rejected, :not_registered}
    end

    test "stays while a call in the background runs, also if the line is idle", context do
      tools = toolbox(%{"slow" => [run: waits()]})
      session = running(context, [Counter, Held.name(tools)])
      :ok = push_and_wait(session, {:call, "slow", %{}}, id: "1", background: true)
      assert_receive {:running, _id, tool}
      await_idle(context)

      # It isn't the one that has the tool.
      assert Shifu.remove_plugin(session, Counter) == {:error, :busy}
      changed(context, Shifu.update_plugin(session, Counter, step: 2))

      send(tool, {:return, "done"})
      await(fn -> :call_finished in types(context) end)
      await_idle(context)
      changed(context, Shifu.remove_plugin(session, Counter))
    end

    test "stays between two Runs, when nothing is open but the line isn't idle", context do
      test = self()
      # The first Run ends with the fourth entry, and there is another one after it.
      proposes = fn session ->
        if session.run == nil and session.number == 4, do: :run, else: :pass
      end

      session = running(context, [Held.name({Step, propose: proposes}), Counter])
      _state = rest(context)

      # The input with the start of its Run is one group, and the end of it the next.
      FaultyTape.after_group(context.faults, 2, fn ->
        send(test, {:writing, self()})
        receive(do: (:go_on -> :ok))
      end)

      {:ok, _ref} = Shifu.push(session, {:user, "hi"}, id: "m1")
      assert_receive {:writing, writer}
      removing = Task.async(fn -> Shifu.remove_plugin(session, Counter) end)
      await_mail(writer)
      send(writer, :go_on)
      assert Task.await(removing) == {:error, :busy}

      await_idle(context)
      assert Enum.count(types(context), &(&1 == :run_finished)) == 2
      changed(context, Shifu.remove_plugin(session, Counter))
    end

    test "doesn't come back if it broke and was about to", context do
      _session = running(context, [])
      %{plugins: plugins} = :sys.get_state(thread(context))
      processes = Map.put(plugins.processes, Brings, {:waiting, make_ref()})
      # Its last tool is done by then.
      gone = LinePlugins.drain(%{plugins | draining: [Brings], processes: processes}, [])
      assert gone.processes == plugins.processes
    end
  end

  defp name(thread), do: Shifu.Plugin.name(thread, :keep)

  @doc "Starts a process once the test says so."
  def start_slowly({:via, _registry, _name} = test) do
    send(Held.pid(test), {:starting, self()})
    receive(do: (:go_on -> Agent.start_link(fn -> nil end)))
  end

  describe "a plugin with processes that is added" do
    test "has nothing proposed and no call started until they are up", context do
      test = self()

      parts = fn _thread ->
        %{
          tools: [%Tool{name: "b", run: waits(test), input_schema: %{}, output_schema: %{}}],
          children: [%{id: :slow, start: {__MODULE__, :start_slowly, [Held.name(test)]}}]
        }
      end

      proposes = fn state ->
        send(test, {:proposes, state.number})
        :pass
      end

      session = running(context, [Held.name({Step, propose: proposes})])
      :ok = Shifu.add_plugin(session, Held.name({Brings, parts: parts}))
      assert_receive {:starting, starting}
      assert %{plugins: %{Brings => :starting}} = Shifu.status(session)

      # The rest goes on: it is written, no Run opens, and a stop works.
      :ok = Shifu.append(session, "n1", Entry.custom_recorded("note", nil))
      {:ok, one} = Shifu.push(session, {:call, "b", %{}}, id: "1")
      {:ok, two} = Shifu.push(session, {:call, "b", %{}}, id: "2")
      await(fn -> in_queue(context) == 2 end)
      _state = rest(context)
      flush()
      assert :ok = Shifu.stop(session, "s1", :run)
      refute_received {:running, _id, _tool}
      refute_received {:proposes, _number}

      send(starting, :go_on)
      assert Shifu.await_reply(one) == :ok
      assert Shifu.await_reply(two) == :ok
      assert_receive {:running, _id, tool}
      assert_receive {:proposes, _number}
      send(tool, {:return, 1})
      await(fn -> match?(%{plugins: %{Brings => :running}}, Shifu.status(session)) end)
    end

    test "has the calls of the open Run wait, and a stop ends one of them", context do
      test = self()

      parts = fn _thread ->
        %{
          tools: [%Tool{name: "b", run: waits(test), input_schema: %{}, output_schema: %{}}],
          children: [%{id: :slow, start: {__MODULE__, :start_slowly, [Held.name(test)]}}]
        }
      end

      session = running(context, [Shifu.StaysOpen])
      :ok = send_and_wait(session, "m1", "hi")
      :ok = Shifu.add_plugin(session, Held.name({Brings, parts: parts}))
      assert_receive {:starting, starting}

      :ok = push_and_wait(session, {:call, "b", %{}}, id: "1")
      :ok = push_and_wait(session, {:call, "b", %{}}, id: "2")
      [first, second] = Enum.sort(Map.keys(Shifu.status(session).calls))
      assert Shifu.stop(session, "s1", first) == :ok
      await(fn -> outcomes(context) == [{first, :cancelled, nil}] end)
      refute_received {:running, _id, _tool}

      send(starting, :go_on)
      assert_receive {:running, ^second, tool}
      send(tool, {:return, 1})
      await(fn -> List.last(outcomes(context)) == {second, :ok, 1} end)
    end
  end

  defp flush do
    receive do
      {:proposes, _number} -> flush()
    after
      0 -> :ok
    end
  end

  describe "after a change" do
    test "a new thread uses the list on the Tape", context do
      session = running(context, [])
      changed(context, Shifu.add_plugin(session, Counter))
      :ok = send_and_wait(session, "m1", "hi")

      crash(context)
      crash(context)
      _state = rest(context)

      assert %{plugins: %{Counter => :no_processes}, assigns: %{counted: 1}} =
               Shifu.status(session)

      assert length(lists(context)) == 2
    end
  end

  describe "Shifu.Plugins.Secrets" do
    defp secrets(more \\ []) do
      {Secrets, [secrets: %{"a" => {__MODULE__, :a}}] ++ more}
    end

    @behaviour Shifu.Plugins.Secrets.Source
    @impl Shifu.Plugins.Secrets.Source
    def fetch(:a), do: {:ok, "value-of-a"}
    def fetch(:b), do: {:ok, "value-of-b"}

    defp reads(context, more \\ []) do
      test = self()

      use_it = fn _args, tool ->
        {:ok, value} = Secrets.fetch(tool, Secrets.secret("a"))
        send(test, {:read, self()})
        receive(do: (:go_on -> {:ok, value}))
      end

      tools = %{"use" => [run: use_it]}
      session = running(context, [secrets() | more] ++ [Held.name(toolbox(tools))])
      :ok = push_and_wait(session, {:call, "use", %{}}, id: "1")
      assert_receive {:read, tool}
      {session, tool}
    end

    test "keeps what was read through a change of its options", context do
      {session, tool} = reads(context)
      more = %{"a" => {__MODULE__, :a}, "b" => {__MODULE__, :b}}
      changed(context, Shifu.update_plugin(session, Secrets, secrets: more))
      send(tool, :go_on)

      await(fn -> Enum.count(types(context), &(&1 == :call_finished)) == 2 end)
      refute inspect(entries(context)) =~ "value-of-a"
    end

    test "still takes out what was read before it was turned off, and nothing read after",
         context do
      {session, tool} = reads(context)

      changed(
        context,
        Shifu.update_plugin(session, Secrets, secrets() |> elem(1) |> Keyword.put(:redact, false))
      )

      send(tool, :go_on)
      await(fn -> Enum.count(types(context), &(&1 == :call_finished)) == 2 end)
      refute inspect(entries(context)) =~ "value-of-a"

      await_idle(context)
      :ok = push_and_wait(session, {:call, "use", %{}}, id: "2")
      assert_receive {:read, tool}
      send(tool, :go_on)
      await(fn -> Enum.count(types(context), &(&1 == :call_finished)) == 4 end)
      assert inspect(entries(context)) =~ "value-of-a"
    end

    test "can't be taken out while a plugin needs it", context do
      session = running(context, [secrets(), Needs])

      assert Shifu.remove_plugin(session, Secrets) ==
               {:error, {:missing_tool, "read_secret", Needs}}
    end
  end
end
