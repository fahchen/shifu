defmodule Shifu.ModelInSessionTest do
  # The model tool, the default loop and the kernel together, with a service
  # that is made up.
  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog
  import Shifu.FakeService, only: [events: 1, respond: 2, stream: 0]

  alias Shifu.DefaultLoop
  alias Shifu.FakeService
  alias Shifu.Model

  @key "sk-very-secret-key"
  @schema %{type: "object", properties: %{q: %{type: "string"}}, required: ["q"]}

  # Brings a tool for the model and one that isn't, and refuses some of it.
  defmodule Files do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_agent, opts) do
      search = %Shifu.Tool{
        name: "search",
        description: "Searches.",
        input_schema: opts[:schema],
        output_schema: %{type: "object"},
        run: fn
          %{"q" => "broken"}, _context -> raise "no index"
          %{"q" => query}, _context -> {:ok, %{found: query}}
        end
      }

      slow = fn _args, _context ->
        send(opts[:test], {:job, self()})
        receive do: (:done -> {:ok, "all green"})
      end

      tests = %{search | name: "run_tests", input_schema: %{}, output_schema: %{}, run: slow}

      %{
        tools: [search, %{search | name: "internal", internal: true}, %{tests | background: true}]
      }
    end

    @impl Shifu.Plugin
    def check_entry(_session, %{type: :call_requested, data: %{args: %{"q" => "private"}}}),
      do: {:deny, "off limits"}

    def check_entry(_session, %{type: :call_requested, data: %{args: %{model: "forbidden"}}}),
      do: {:deny, "too expensive"}

    def check_entry(_session, %{type: :call_finished, data: %{value: %{found: "secret"}}}),
      do: {:deny, "a secret"}

    def check_entry(_session, _entry), do: :ok
  end

  # Says something else than a loop can use, then something it can.
  defmodule Sloppy do
    @behaviour Shifu.Model.Provider

    @impl Shifu.Model.Provider
    def init(opts), do: opts[:answers]

    @impl Shifu.Model.Provider
    def request(_request, _emit, answers),
      do: {:ok, Agent.get_and_update(answers, fn [answer | rest] -> {answer, rest} end)}
  end

  # A capture stays the same after a restart.
  def key, do: @key

  test "asks, runs the tool and asks again with its result", context do
    url = FakeService.start([asks_for([{"search", ~s({"q":"a"})}]), says("found it")])
    agent = start_model(context, url)

    :ok = Shifu.subscribe(agent)
    :ok = Shifu.send_input(agent, "m1", "look for a")
    assert_receive {:shifu, _id, {:entry, %{type: :run_finished}}}, 1_000

    assert_receive {:shifu, _id, {:notice, {:output, 6, {:text, "found it"}}}}

    # The internal tools are not offered
    assert_receive {:request, 1, %{body: body}}

    assert [
             %{"function" => %{"name" => "run_tests"}},
             %{"function" => %{"name" => "search", "parameters" => %{"required" => ["q"]}}}
           ] =
             JSON.decode!(body)["tools"]

    assert [
             %{"role" => "user"},
             %{"role" => "assistant", "tool_calls" => [%{"id" => "c0"}]},
             result
           ] =
             messages(2)

    assert result == %{"role" => "tool", "tool_call_id" => "c0", "content" => ~s({"found":"a"})}
    assert %{data: %{args: %{model: "large"}}} = Enum.at(entries(context), 1)
  end

  test "the streamed answer is there in full before the outcome, and nothing after it", context do
    pieces = for number <- 1..300, do: "#{number} "
    chunks = for piece <- pieces, do: %{"choices" => [%{"delta" => %{"content" => piece}}]}
    done = %{"choices" => [%{"delta" => %{}, "finish_reason" => "stop"}]}
    url = FakeService.start([[stream(), events(chunks), events([done, "[DONE]"])]])
    agent = start_model(context, url)
    :ok = Shifu.subscribe(agent)
    :ok = Shifu.send_input(agent, "m1", "count")

    {streamed, %{value: %{text: text}}} = streamed(2)
    assert streamed == pieces
    assert text == Enum.join(pieces)
    assert_receive {:shifu, _id, {:entry, %{type: :run_finished}}}
    refute_received {:shifu, _id, {:notice, {:output, _call, _piece}}}
  end

  test "nothing is streamed any more once a request is stopped", context do
    piece = events([%{"choices" => [%{"delta" => %{"content" => "a"}}]}])
    url = FakeService.start([[stream(), {:repeat, elem(piece, 1)}]])
    agent = start_model(context, url)
    :ok = Shifu.subscribe(agent)
    :ok = Shifu.send_input(agent, "m1", "hi")
    assert_receive {:shifu, _id, {:notice, {:output, 2, {:text, "a"}}}}
    :ok = Shifu.stop(agent, "s1", :run)

    {streamed, %{outcome: :cancelled}} = streamed(2)
    assert Enum.uniq(streamed) in [[], ["a"]]
    assert_receive {:closed, 1}
    # The agent has gone through all that was sent before
    _state = :sys.get_state(pid(context))
    refute_received {:shifu, _id, {:notice, {:output, _call, _piece}}}
  end

  test "tells the model why its calls were not done", context do
    calls = [
      {"search", ~s({"q":1})},
      {"search", ""},
      {"search", ~s({"q":"private"})},
      {"search", ~s({"q":"secret"})},
      {"internal", ~s({"q":"a"})},
      {"nothing", "{}"},
      {"model", "{}"}
    ]

    url = FakeService.start([asks_for(calls), says("sorry")])
    :ok = Shifu.send_input(start_model(context, url), "m1", "go")
    results = for %{"role" => "tool", "content" => content} <- messages(2), do: content

    assert [
             "Not done, the arguments are wrong:\n" <> type,
             "Not done, the arguments are wrong:\n" <> missing,
             "Not done, it was denied: off limits",
             "The result was denied: a secret\nIt was done, but its result can't be shown.",
             "Not done, there is no such tool.",
             "Not done, there is no such tool.",
             "Not done, there is no such tool."
           ] = results

    assert type =~ "q" and type =~ "string"
    assert missing =~ "required"
  end

  test "tells the result of a call in the background once it is there", context do
    url = FakeService.start([asks_for([{"run_tests", "{}"}]), says("running"), says("green")])
    :ok = Shifu.send_input(start_model(context, url), "m1", "test it")
    assert_receive {:job, job}

    assert [_input, _answer, %{"role" => "tool", "content" => content}] = messages(2)
    assert content == "Running.\nIt goes on in the background. Its result comes later."
    await(fn -> :run_finished in types(context) end)

    send(job, :done)

    assert [_input, _asks, %{"content" => ^content}, %{"content" => "running"}, note] =
             messages(3)

    assert note == %{"role" => "user", "content" => "Result of run_tests {}:\nall green"}
  end

  test "comes to the same end wherever the Session is restarted", context do
    # Answers by what it is told, so a repeated request gets the same answer
    service = fn %{body: body} ->
      case Enum.count(JSON.decode!(body)["messages"], &(&1["role"] == "tool")) do
        0 -> asks_for([{"search", ~s({"q":"a"})}, {"search", "{}"}])
        2 -> says("found it")
      end
    end

    url = FakeService.start([service])

    for last <- 1..9 do
      context = %{context | id: "#{context.id} #{last}"}
      agent = start_model(context, url)
      :ok = Shifu.send_input(agent, "m1", "look for a")
      await(fn -> length(types(context)) >= last end)
      :ok = Shifu.close_session(context.id)

      start_model(context, url)
      await(fn -> :run_finished in types(context) end)
      :ok = Shifu.close_session(context.id)

      assert %{outcome: :ok, value: %{text: "found it"}} = finished(context)
      # What was lost is not done again by itself, only the request to the model is sent again
      tools = for %{type: :call_requested, data: data} <- entries(context), do: data.tool
      assert Enum.count(tools, &(&1 == "search")) == 2
      assert Enum.count(tools, &(&1 == "model")) in 2..3
      assert Enum.count(types(context), &(&1 == :call_finished)) == length(tools)
    end
  end

  test "a request that a plugin denies is not repeated", context do
    service = FakeService.start([[]])
    agent = start_model(context, service, model_params: %{model: "forbidden"})
    :ok = Shifu.send_input(agent, "m1", "hi")
    await(fn -> Shifu.status(agent)[:wait] == :model_failed end)
    assert types(context) == [:input_received, :call_requested, :call_finished]
    assert %{outcome: :denied, value: "too expensive"} = finished(context)
    refute_received {:request, _, _}
  end

  test "a request that takes too long is sent once more and then given up", context do
    url = FakeService.start([[stream(), {:repeat, ": ping\n"}]])
    agent = start_model(context, url, model: [request_timeout: 100], max_retries: 1)
    :ok = Shifu.send_input(agent, "m1", "hi")
    assert_receive {:closed, 1}, 1_000
    assert_receive {:closed, 2}, 1_000
    await(fn -> Shifu.status(agent)[:wait] == :model_failed end)

    assert [%{outcome: :error, value: :timeout}, %{outcome: :error, value: :timeout}] =
             all_finished(context)

    refute_received {:request, 3, _request}
  end

  test "a request whose process dies is sent again", context do
    url = FakeService.start([[stream(), {:repeat, ": ping\n"}], says("again")])
    :ok = Shifu.send_input(start_model(context, url), "m1", "hi")
    assert_receive {:repeating, 1, _service}
    Process.exit(Shifu.Kernel.Names.whereis({:call, context.id, 2}), :kill)
    assert_receive {:closed, 1}
    await(fn -> :run_finished in types(context) end)

    assert [%{outcome: :error, value: {:exit, "killed"}}, %{value: %{text: "again"}}] =
             all_finished(context)
  end

  test "an answer that the loop can't use is a failed request", context do
    answers = [%{text: "hi", tools: "none"}, %{text: nil, tools: [%{args: %{}}]}, %{text: "ok"}]
    answers = start_supervised!({Agent, fn -> answers end})

    plugins = [{Model, provider: {Sloppy, answers: answers}}, DefaultLoop]
    agent = start(context, plugins: plugins)

    :ok = Shifu.send_input(agent, "m1", "hi")
    await(fn -> :run_finished in types(context) end)

    assert [
             %{outcome: :error, value: {:invalid_output, [no_list], %{tools: "none"}}},
             %{
               outcome: :error,
               value: {:invalid_output, [_no_name | _more], %{text: nil, tools: [%{args: %{}}]}}
             },
             %{outcome: :ok, value: %{text: "ok", tools: []}}
           ] = all_finished(context)

    assert no_list =~ "tools"
  end

  test "a model that insists on what fails is told to do something else", context do
    asks = asks_for([{"search", ~s({"q":"broken"})}])
    url = FakeService.start([asks, asks, asks, asks, says("I give up")])
    :ok = Shifu.send_input(start_model(context, url), "m1", "look")

    results = for %{"role" => "tool", "content" => content} <- messages(5), do: content
    assert [broken, broken, broken, "Not done.\nThe last 3 calls" <> _more] = results

    assert broken ==
             "Error: ** (RuntimeError) no index\n" <>
               "It broke, and part of it may have been done. Look before you do it again."
  end

  test "wrong options keep the Session from starting, and don't show a key", context do
    for model <- [[], [provider: {Shifu.Model.OpenAI, base_url: "x", api_key: @key}]] do
      assert {:error, reason} =
               Shifu.start_session(
                 id: context.id,
                 tape: context.storage,
                 plugins: [{Model, model}, DefaultLoop]
               )

      assert inspect(reason) =~ "ArgumentError"
      refute inspect(reason, limit: :infinity) =~ @key
    end
  end

  test "an input that arrives during a request is answered next", context do
    url = FakeService.start([slowly("one"), says("two")])
    agent = start_model(context, url)
    :ok = Shifu.send_input(agent, "m1", "first")
    assert_receive {:repeating, 1, service}
    :ok = Shifu.send_input(agent, "m2", "second")
    FakeService.stop(service)

    assert_receive {:request, 2, %{body: body}}

    assert [%{"content" => "first"}, %{"role" => "assistant"}, %{"content" => "second"}] =
             JSON.decode!(body)["messages"]
  end

  test "a stop ends the request and closes the connection", context do
    url = FakeService.start([[stream(), {:repeat, ": ping\n"}]])
    agent = start_model(context, url)
    :ok = Shifu.send_input(agent, "m1", "hi")
    assert_receive {:repeating, 1, _service}
    :ok = Shifu.stop(agent, "s1", :run)
    assert_receive {:closed, 1}
    await(fn -> :run_finished in types(context) end)
    assert %{outcome: :cancelled, value: nil} = finished(context)
    assert Shifu.status(agent).run == nil
  end

  test "an answer that beats a stop stays, and starts no tools", context do
    [stream, answer] = asks_for([{"search", ~s({"q":"a"})}])
    url = FakeService.start([[stream, {:repeat, ": ping\n"}, answer], says("fine")])
    agent = start_model(context, url)
    :ok = Shifu.send_input(agent, "m1", "hi")
    assert_receive {:repeating, 1, service}

    # The stop is first in line, the answer comes before the agent gets to it
    pid = pid(context)
    :ok = :sys.suspend(pid)
    stop = Task.async(fn -> Shifu.stop(agent, "s1", :run) end)
    await(fn -> Process.info(pid, :message_queue_len) != {:message_queue_len, 0} end)
    FakeService.stop(service)
    await(fn -> elem(Process.info(pid, :message_queue_len), 1) >= 2 end)
    :ok = :sys.resume(pid)

    assert Task.await(stop) == :ok
    await(fn -> :run_finished in types(context) end)
    assert %{outcome: :ok, value: %{tools: [%{name: "search"}]}} = finished(context)
    assert Enum.count(types(context), &(&1 == :call_requested)) == 1

    :ok = Shifu.send_input(agent, "m2", "go on")

    assert [_hi, %{"tool_calls" => [_search]}, result, %{"content" => "go on"}] = messages(2)
    assert %{"role" => "tool", "content" => "Cancelled.\nIt never started."} = result
  end

  test "a request goes on if only the agent crashes", context do
    url = FakeService.start([slowly("one")])
    agent = start_model(context, url)
    :ok = Shifu.send_input(agent, "m1", "hi")
    assert_receive {:repeating, 1, service}
    crash(context)
    FakeService.stop(service)
    await(fn -> :run_finished in types(context) end)
    assert %{outcome: :ok, value: %{text: "one"}} = finished(context)
    assert_received {:request, 1, _request}
    refute_received {:request, 2, _request}
  end

  test "a request is sent again after the Session was restarted", context do
    url = FakeService.start([[stream(), {:repeat, ": ping\n"}], says("again")])
    agent = start_model(context, url)
    :ok = Shifu.send_input(agent, "m1", "hi")
    assert_receive {:repeating, 1, _service}
    :ok = Shifu.close_session(context.id)
    assert_receive {:closed, 1}

    start_model(context, url)
    await(fn -> :run_finished in types(context) end)

    assert [%{outcome: :unknown, value: :lost}, %{outcome: :ok, value: %{text: "again"}}] =
             all_finished(context)

    # The new request says the same
    assert_receive {:request, 1, %{body: body}}
    assert_receive {:request, 2, %{body: ^body}}
  end

  test "failed requests are tried again, up to a point", context do
    broken = [stream(), events([%{"choices" => [%{"delta" => %{"content" => "hel"}}]}])]
    error = [respond(500, ~s({"error":"no"}))]
    url = FakeService.start([error, broken, [{:error, :econnrefused}], says("ok")])
    agent = start_model(context, url, max_retries: 2)
    :ok = Shifu.send_input(agent, "m1", "hi")
    await(fn -> Shifu.status(agent)[:wait] == :model_failed end)

    assert [{:http_status, 500, "no"}, :cut_off, {:connection, _reason}] =
             for(%{value: value} <- all_finished(context), do: value)

    :ok = Shifu.append(agent, "r1", DefaultLoop.retry_model())
    await(fn -> :run_finished in types(context) end)
    assert %{outcome: :ok, value: %{text: "ok"}} = finished(context)
  end

  test "an answer that the service interrupts is asked for again, and its calls are not done",
       context do
    # DeepSeek
    text = interrupted(%{"content" => "hel"}, "insufficient_system_resource")
    call = %{"index" => 0, "id" => "c0", "function" => %{"name" => "run_tests"}}
    calls = interrupted(%{"tool_calls" => [call]}, "aborted")
    url = FakeService.start([text, calls, says("hello")])
    :ok = Shifu.send_input(start_model(context, url), "m1", "hi")
    await(fn -> :run_finished in types(context) end)

    assert [
             {:unfinished_answer, "insufficient_system_resource"},
             {:unfinished_answer, "aborted"},
             %{text: "hello"}
           ] = for(%{value: value} <- all_finished(context), do: value)

    refute_received {:job, _job}
  end

  test "the key is neither on the Tape nor in a snapshot or the log", context do
    log =
      capture_log(fn ->
        garbage = [stream(), {:send, "nonsense"}, {:error, :closed}]
        denied = [respond(500, "wrong key #{@key}")]
        url = FakeService.start([garbage, denied, [stream(), {:repeat, ": ping\n"}]])
        agent = start_model(context, url, snapshot_every: 1)
        :ok = Shifu.send_input(agent, "m1", "hi")
        assert_receive {:repeating, 3, _service}, 1_000
        crash(context)
        :ok = Shifu.stop(agent, "s1", :run)
        await(fn -> :run_finished in types(context) end)
        # What the log shows of a process that crashes with its state
        require Logger
        state = :sys.get_state(pid(context))
        Logger.error(inspect(state, limit: :infinity, structs: false))
      end)

    assert log =~ "max_retries"
    refute log =~ @key
    refute inspect(entries(context), limit: :infinity) =~ @key
    memory = :sys.get_state(elem(context.storage, 1)[:server])
    refute inspect(memory, limit: :infinity, printable_limit: :infinity) =~ @key
  end

  test "a function for the key that breaks doesn't show it", context do
    log =
      capture_log(fn ->
        broken = fn -> {:ok, _key} = Process.get(:vault, {:error, @key}) end
        service = FakeService.start([[]])

        provider =
          {Shifu.Model.OpenAI,
           base_url: service.url, api_key: broken, req_options: service.options}

        agent = start(context, plugins: [{Model, provider: provider}, DefaultLoop])
        :ok = Shifu.send_input(agent, "m1", "hi")
        await(fn -> Shifu.status(agent)[:wait] == :model_failed end)
      end)

    assert %{value: {:exit, text}} = finished(context)
    assert text == "** (RuntimeError) the function for :api_key broke with MatchError"
    assert log =~ text
    refute log =~ @key
  end

  defp start_model(context, url, opts \\ []) do
    {model, opts} = Keyword.pop(opts, :model, [])
    {loop, opts} = Keyword.split(opts, [:model_params, :max_retries])

    {base_url, req_options} =
      case url do
        %{url: url, options: options} -> {url, options}
        url -> {url, []}
      end

    provider =
      {Shifu.Model.OpenAI,
       [base_url: base_url, api_key: &__MODULE__.key/0, req_options: req_options]}

    plugins = [
      {Files, schema: @schema, test: self()},
      {Model, [provider: provider] ++ model},
      {DefaultLoop, Keyword.merge([model_params: %{model: "large"}], loop)}
    ]

    start(context, [plugins: plugins] ++ opts)
  end

  defp asks_for(calls) do
    calls =
      for {{name, arguments}, index} <- Enum.with_index(calls) do
        %{
          "index" => index,
          "id" => "c#{index}",
          "function" => %{"name" => name, "arguments" => arguments}
        }
      end

    [
      stream(),
      events([
        %{"choices" => [%{"delta" => %{"tool_calls" => calls}, "finish_reason" => "tool_calls"}]},
        "[DONE]"
      ])
    ]
  end

  defp says(text), do: [stream(), events([answer(text), "[DONE]"])]
  defp slowly(text), do: [stream(), {:repeat, ": ping\n"}, events([answer(text), "[DONE]"])]

  defp interrupted(delta, reason) do
    chunk = %{"choices" => [%{"delta" => delta, "finish_reason" => reason}]}
    [stream(), events([chunk, "[DONE]"])]
  end

  defp answer(text),
    do: %{"choices" => [%{"delta" => %{"content" => text}, "finish_reason" => "stop"}]}

  # The text that comes before the outcome of a call, in the order it comes
  defp streamed(call_id, pieces \\ []) do
    assert_receive {:shifu, _id, message}
                   when elem(message, 0) == :notice or elem(message, 1).type == :call_finished

    case message do
      {:entry, %{data: %{call_id: ^call_id} = data}} -> {Enum.reverse(pieces), data}
      {:notice, {:output, ^call_id, {:text, piece}}} -> streamed(call_id, [piece | pieces])
      _other -> streamed(call_id, pieces)
    end
  end

  # What a request told the model
  defp messages(number) do
    assert_receive {:request, ^number, %{body: body}}, 1_000
    JSON.decode!(body)["messages"]
  end

  defp finished(context), do: List.last(all_finished(context))

  defp all_finished(context),
    do: for(%{type: :call_finished, data: data} <- entries(context), do: data)
end
