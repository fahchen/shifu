defmodule Shifu.Examples.RewindTest do
  @moduledoc "What a rewind means for the examples."

  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.Budget
  alias Shifu.Examples.Builds.Watcher
  alias Shifu.Examples.SlackBridge
  alias Shifu.SmallLoop

  setup context do
    test = self()
    runs = start_supervised!({Agent, fn -> [] end})

    run = fn name, result ->
      fn _args, _context ->
        Agent.update(runs, &[name | &1])
        result.()
      end
    end

    wait = fn ->
      send(test, {:running, self()})

      receive do
        :go -> {:ok, "done"}
      end
    end

    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      Agent.update(runs, &["model" | &1])

      tools =
        case List.last(messages) do
          %{role: :user, content: "use " <> tool} -> [%{name: tool, args: %{}}]
          _other -> []
        end

      {:ok, %{text: "ok", tools: tools}}
    end

    toolbox = %{
      "model" => [run: model],
      "search" => [run: run.("search", fn -> {:ok, "found"} end)],
      "wait" => [run: run.("wait", wait)],
      "later" => [run: run.("later", wait), background: true]
    }

    Map.merge(context, %{runs: runs, toolbox: toolbox})
  end

  defp open_session(context, plugins),
    do: start(context, plugins: plugins, toolbox: context.toolbox)

  # Sends an input and waits until the Run it opens is over. The answer to the input
  # comes as soon as that is written.
  defp say(context, session, id, text) do
    :ok = send_and_wait(session, id, text)
    over(context, session)
  end

  # No Run is open between two that follow from each other either.
  defp over(context, _session), do: await_idle(context)

  defp at(session), do: Shifu.status(session).position

  defp session(context), do: rest(context).runtime.kernel.session

  describe "a plugin that looks at the whole Tape" do
    test "Budget still counts what was spent", context do
      session = open_session(context, [{Budget, max: 9}, SmallLoop])
      :ok = say(context, session, "m1", "one")
      :ok = say(context, session, "m2", "two")
      position = at(session)
      for id <- 3..5, do: :ok = say(context, session, "m#{id}", "more")
      assert session(context).private[Budget].used == 5

      :ok = Shifu.rewind(session, "r1", position)
      assert session(context).private[Budget].used == 5
    end

    test "AutoLint knows of files changed in what was left", context do
      edit = [run: fn _args, _context -> {:ok, "edited"} end]
      toolbox = Map.put(context.toolbox, "edit_file", edit)
      session = open_session(%{context | toolbox: toolbox}, [AutoLint, SmallLoop])
      :ok = say(context, session, "m1", "one")
      position = at(session)
      :ok = say(context, session, "m2", "use edit_file")
      assert session(context).assigns.lint == :ok

      :ok = Shifu.rewind(session, "r1", position)
      assert %{calls: calls} = session(context).private[AutoLint]
      assert calls == %{}
      assert session(context).assigns.lint == :ok
    end
  end

  describe "the examples" do
    test "the watcher of Builds leaves a build alone that a line has left", context do
      service = start_supervised!({Agent, fn -> [] end}, id: :service)
      state = %{thread: :none, service: {Agent, service}, seen: %{}, starting: MapSet.new()}
      requested = %{Entry.call_requested("start_build", %{}) | line: "main", number: 1}
      left = %{Entry.call_finished({"main", 1}, :cancelled, :rewound) | line: "main", number: 2}

      {:noreply, state} = Watcher.handle_info({:shifu, context.id, {:entry, requested}}, state)
      {:noreply, state} = Watcher.handle_info({:shifu, context.id, {:entry, left}}, state)
      # It never asked the service, which has no such function, and waits for what becomes
      # of the call.
      assert state.starting == MapSet.new([{"main", 1}])
    end

    test "SlackBridge posts no answer of a fork" do
      call = %Shifu.Session.Call{tool: "model", args: %{}, source: nil, meta: %{}}

      session = %{
        Shifu.Session.new("s_1")
        | line: "3",
          calls: %{{"main", 1} => call},
          private: %{queue: [], sending: nil}
      }

      entry = Entry.call_finished({"main", 1}, :ok, %{text: "done", tools: []})
      session = SlackBridge.apply_entry(session, entry)
      assert SlackBridge.propose(session) == :pass
      assert {:ok, [%{type: :call_requested}]} = SlackBridge.propose(%{session | line: "main"})
    end
  end
end
