defmodule Shifu.Plugins.ForkingTest do
  @moduledoc "`Shifu.Plugins.Forking`: the model marks a point and goes back."

  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Forking

  # What it does is up to the test.
  defmodule Gatekeeper do
    use Shifu.Scripted, only: [:prepare_entry, :check_entry]
  end

  defmodule Late do
    use Shifu.Scripted, only: []
  end

  setup context do
    test = self()
    script = start_supervised!({Agent, fn -> [] end}, id: :script)
    runs = start_supervised!({Agent, fn -> [] end}, id: :runs)

    # Answers with what is next in the script, and says nothing more after it.
    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      send(test, {:asked, messages})

      next =
        Agent.get_and_update(script, fn
          [] -> {[], []}
          [next | rest] -> {next, rest}
        end)

      # A held answer is not there before the test says so.
      tools =
        case next do
          {:held, tools} ->
            send(test, {:answering, self()})

            receive do
              :go -> tools
            end

          tools ->
            tools
        end

      {:ok, %{text: "ok", tools: for({name, args} <- tools, do: %{name: name, args: args})}}
    end

    run = fn name ->
      fn _args, _context ->
        Agent.update(runs, &[name | &1])
        {:ok, "#{name} done"}
      end
    end

    wait = fn _args, _context ->
      send(test, {:running, self()})

      receive do
        :go -> {:ok, "waited"}
      end
    end

    jump = fn %{"to" => to}, _context -> {:rewind, to, "jumped"} end

    # A rewind that waits until the test lets it return.
    back = fn %{"summary" => summary}, _context ->
      send(test, {:back, summary, self()})

      receive do
        :go -> {:rewind, :last_input, summary}
      end
    end

    toolbox = %{
      "model" => [run: model],
      "search" => [run: run.("search")],
      "edit" => [run: run.("edit")],
      "wait" => [run: wait],
      "later" => [run: wait, background: true],
      "jump" => [run: jump, output_schema: %{type: "string"}],
      "back" => [run: back]
    }

    Map.merge(context, %{script: script, runs: runs, toolbox: toolbox})
  end

  defp open_session(context, plugins \\ [Forking, DefaultLoop], opts \\ []),
    do: start(context, [plugins: plugins, toolbox: context.toolbox] ++ opts)

  defp script(context, answers), do: Agent.update(context.script, fn _old -> answers end)

  defp mark(name), do: {"mark", %{"name" => name}}
  defp rewind(summary), do: {"rewind", %{"summary" => summary}}
  defp rewind(summary, to), do: {"rewind", %{"summary" => summary, "to" => to}}

  # Sends an input and waits until the Run it opens is over.
  defp say(context, session, id, text) do
    :ok = send_and_wait(session, id, text)
    over(context, session)
  end

  # No Run is open between two that follow from each other either.
  defp over(context, _session), do: await_idle(context)

  defp session(context), do: rest(context).runtime.kernel.session
  defp messages(context), do: session(context).assigns.messages

  defp ran(context), do: context.runs |> Agent.get(& &1) |> Enum.reverse()

  defp went_back(context), do: Enum.count(all_entries(context), &(&1.type == :thread_rewound))

  # What the model was told of the last call of a tool that is still in the conversation.
  defp told(context, tool) do
    %{content: content} =
      context |> messages() |> Enum.filter(&(&1[:name] == tool)) |> List.last()

    content
  end

  defp users(context),
    do: for(%{role: :user, content: content} <- messages(context), do: content)

  test "takes no options" do
    assert_raise ArgumentError, "unknown or repeated options [:max]", fn ->
      Forking.init(Shifu.thread("forking"), max: 3)
    end
  end

  describe "without the plugin" do
    test "the model has none of the tools", context do
      session = open_session(context, [DefaultLoop])
      :ok = say(context, session, "m1", "one")
      tools = Map.keys(session(context).tools)
      assert Enum.filter(tools, &(&1 in ["fork", "mark", "rewind"])) == []
    end
  end

  describe "rewind" do
    test "goes back to right after the last input, and the Run goes on", context do
      session = open_session(context)
      script(context, [[{"search", %{}}], [rewind("found nothing")]])

      :ok = say(context, session, "m1", "look")

      assert [input] =
               Enum.filter(
                 all_entries(context),
                 &(&1.type == :input_received and &1.data.input_id == "m1")
               )

      {before, [rewound, left, started, said | _rest]} =
        Enum.split_while(all_entries(context), &(&1.type != :thread_rewound))

      [outcome, ended] = Enum.take(before, -2)

      assert %{type: :call_finished, data: %{outcome: :ok, value: %{rewound_to: to}}} = outcome
      assert to == Entry.position(input)
      assert %{type: :thread_rewound, data: %{from: ^to, rewind_id: nil}} = rewound
      # The Run it was asked for in, and the one that was open there.
      assert %{type: :run_finished, data: %{status: :completed}} = ended
      assert %{type: :run_finished, data: %{status: :cancelled, reason: :rewound}} = left
      assert %{type: :run_started, data: %{kind: :model, fresh: false}} = started
      assert %{type: :input_received, data: data} = said
      assert data.input_id == {:rewind, outcome.data.call_id}
      assert data.meta == %{rewound_to: to}

      assert data.content ==
               "found nothing\n\nThese tools ran in the part that was left behind: search. " <>
                 "What they changed, such as files, has not been taken back."

      assert users(context) == ["look", data.content]
      assert [%{role: :user}, %{role: :user}, %{role: :assistant}] = messages(context)
      assert ran(context) == ["search"]

      assert [%{type: :run_finished, data: %{status: :completed}} | _earlier] =
               Enum.reverse(all_entries(context))

      assert Enum.count(all_entries(context), &(&1.type == :run_finished)) == 4
    end

    test "says nothing of tools if none ran", context do
      session = open_session(context)
      script(context, [[rewind("nothing to see")]])
      :ok = say(context, session, "m1", "look")
      assert users(context) == ["look", "nothing to see"]
    end

    test "goes back to a mark, also after the Session was closed", context do
      session = open_session(context)
      script(context, [[{"search", %{}}], [mark("here"), {"search", %{}}]])
      :ok = say(context, session, "m1", "look")
      before = messages(context)
      :ok = Shifu.close_session(context.id)

      session = open_session(context)
      script(context, [[{"edit", %{}}], [rewind("did not work", "here")]])
      :ok = say(context, session, "m2", "go on")

      # All up to the results of the answer that made the mark.
      {kept, after_mark} = Enum.split(messages(context), 6)
      assert kept == Enum.take(before, 6)

      assert [%{role: :user, content: "did not work\n\n" <> hint}, %{role: :assistant}] =
               after_mark

      assert hint =~ "left behind: edit."
      assert Map.keys(session(context).assigns.marks) == ["here"]
    end

    test "to a mark that there is none of is an error for the model", context do
      session = open_session(context)
      script(context, [[rewind("back", "nowhere")]])
      :ok = say(context, session, "m1", "look")
      assert told(context, "rewind") == {:error, ~s(there is no mark named "nowhere")}
      assert went_back(context) == 0
    end
  end

  describe "plugins" do
  end

  describe "a plugin that comes back" do
  end

  describe "what stays of the conversation" do
    test "is sent to the model byte for byte as before", context do
      events = {:response, 200, [{"content-type", "text/event-stream"}]}

      answer = fn delta, reason ->
        choice = %{"index" => 0, "delta" => delta, "finish_reason" => reason}

        [
          events,
          {:send, ["data: ", JSON.encode!(%{"choices" => [choice]}), "\n\n"]},
          {:send, "data: [DONE]\n\n"}
        ]
      end

      asks = fn name, arguments ->
        function = %{"name" => name, "arguments" => JSON.encode!(arguments)}
        call = %{"index" => 0, "id" => "c_#{name}", "function" => function}
        answer.(%{"tool_calls" => [call]}, "tool_calls")
      end

      service =
        Shifu.FakeService.start([
          asks.("mark", %{name: "here"}),
          asks.("search", %{}),
          asks.("rewind", %{summary: "nothing", to: "here"}),
          answer.(%{"content" => "done"}, "stop")
        ])

      provider =
        {Shifu.Plugins.Model.OpenAI,
         base_url: "http://service.test/v1", api_key: &__MODULE__.key/0, req_options: service}

      session =
        open_session(%{context | toolbox: Map.delete(context.toolbox, "model")}, [
          Forking,
          {Shifu.Plugins.Model, retry_delay: 0, provider: provider},
          {DefaultLoop, model_params: %{model: "large"}}
        ])

      :ok = say(context, session, "m1", "look")

      [_first, second, _third, fourth] =
        for number <- 1..4 do
          assert_receive {:request, ^number, %{body: body}}
          body
        end

      # All the messages of the second request, as text, open the last one.
      [kept, _rest] = String.split(second, ~s(],"model":), parts: 2)
      assert String.starts_with?(fourth, kept <> ",")
      assert JSON.decode!(fourth)["tools"] == JSON.decode!(second)["tools"]
    end
  end

  def key, do: "made-up"
end
