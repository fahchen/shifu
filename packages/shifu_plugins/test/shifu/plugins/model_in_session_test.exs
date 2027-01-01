defmodule Shifu.Plugins.ModelInSessionTest do
  # The model tool, the default loop and the kernel together, with a service
  # that is made up.
  use Shifu.SessionCase, async: true

  import Shifu.ModelCase

  import ExUnit.CaptureLog

  alias Shifu.FakeService
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model

  @key "sk-very-secret-key"
  @url "http://service.test/v1"
  @events {:response, 200, [{"content-type", "text/event-stream"}]}
  @done "data: [DONE]\n\n"
  @schema %{type: "object", properties: %{q: %{type: "string"}}, required: ["q"]}

  # Brings a tool for the model and one that isn't, and refuses some of it.
  defmodule Files do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, opts) do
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
        send(Shifu.Held.pid(opts[:test]), {:job, self()})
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
    @behaviour Shifu.Plugins.Model.Provider

    @impl Shifu.Plugins.Model.Provider
    def init(opts), do: opts[:answers]

    @impl Shifu.Plugins.Model.Provider
    def request(_request, _emit, answers),
      do: {:ok, Agent.get_and_update(answers, fn [answer | rest] -> {answer, rest} end)}
  end

  # A capture stays the same after a restart.
  def key, do: @key

  test "asks, runs the tool and asks again with its result", context do
    service = FakeService.start([asks_for([{"search", ~s({"q":"a"})}]), says("found it")])
    session = start_model(context, service)

    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "look for a")
    assert_receive {:shifu, _id, {:entry, %{type: :run_finished}}}

    assert_receive {:shifu, _id, {:notice, {:output, {"main", 10}, {:text, "found it"}}}}

    # The internal tools are not offered
    assert_receive {:request, 1, %{url: @url <> "/chat/completions", body: body}}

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
    assert %{data: %{args: %{model: "large"}}} = Enum.at(entries(context), 2)
  end

  test "the streamed answer is there in full before the outcome, and nothing after it", context do
    pieces = for number <- 1..300, do: "#{number} "
    sends = for piece <- pieces, do: {:send, chunk(%{"content" => piece})}
    done = [{:send, chunk(%{}, "stop")}, {:send, @done}]
    service = FakeService.start([[@events | sends] ++ done])
    session = start_model(context, service)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "count")

    {streamed, %{value: %{text: text}}} = streamed({"main", 4})
    assert streamed == pieces
    assert text == Enum.join(pieces)
    assert_receive {:shifu, _id, {:entry, %{type: :run_finished}}}
    refute_received {:shifu, _id, {:notice, {:output, _call, _piece}}}
  end

  test "nothing is streamed any more once a request is stopped", context do
    service = FakeService.start([[@events, {:repeat, chunk(%{"content" => "a"})}]])
    session = start_model(context, service)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:shifu, _id, {:notice, {:output, {"main", 4}, {:text, "a"}}}}
    :ok = Shifu.stop(session, "s1", :run)

    {streamed, %{outcome: :cancelled}} = streamed({"main", 4})
    assert Enum.uniq(streamed) in [[], ["a"]]
    assert_receive {:closed, 1}
    # The thread has gone through all that was sent before
    _state = rest(context)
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

    service = FakeService.start([asks_for(calls), says("sorry")])
    :ok = send_and_wait(start_model(context, service), "m1", "go")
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
    service = FakeService.start([asks_for([{"run_tests", "{}"}]), says("running"), says("green")])
    :ok = send_and_wait(start_model(context, service), "m1", "test it")
    assert_receive {:job, job}

    assert [_input, _answer, %{"role" => "tool", "content" => content}] = messages(2)
    assert content == "Running.\nIt goes on in the background. Its result comes later."
    await(fn -> Enum.count(types(context), &(&1 == :run_finished)) == 2 end)

    send(job, :done)

    assert [_input, _asks, %{"content" => ^content}, %{"content" => "running"}, note] =
             messages(3)

    assert note == %{"role" => "user", "content" => "Result of run_tests {}:\nall green"}
  end

  test "comes to the same end wherever the Session is restarted", context do
    # Answers by what it is told, so a repeated request gets the same answer
    service =
      FakeService.start(fn %{body: body} ->
        case Enum.count(JSON.decode!(body)["messages"], &(&1["role"] == "tool")) do
          0 -> asks_for([{"search", ~s({"q":"a"})}, {"search", "{}"}])
          2 -> says("found it")
        end
      end)

    for last <- 1..13 do
      context = %{context | id: "#{context.id} #{last}"}
      session = start_model(context, service)
      :ok = send_and_wait(session, "m1", "look for a")
      await(fn -> length(types(context)) >= last end)
      :ok = Shifu.close_session(context.id)

      start_model(context, service)
      await_idle(context)
      :ok = Shifu.close_session(context.id)

      assert %{outcome: :ok, value: %{text: "found it"}} = finished(context)
      # What was lost is not done again by itself. Only the request to the model is sent again,
      # and stays the same call.
      tools = for %{type: :call_requested, data: data} <- entries(context), do: data.tool
      assert Enum.count(tools, &(&1 == "search")) == 2
      assert Enum.count(tools, &(&1 == "model")) == 2
      assert Enum.count(types(context), &(&1 == :call_finished)) == length(tools)
    end
  end

  test "a request that a plugin denies is not repeated", context do
    session = start_model(context, FakeService.start([]), model_params: %{model: "forbidden"})
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> model_failed?(context) end)

    assert types(context) == [
             :run_started,
             :input_received,
             :call_requested,
             :call_finished,
             :run_finished
           ]

    assert %{outcome: :denied, value: "too expensive"} = finished(context)
  end

  test "a request that takes too long is sent once more and then given up", context do
    # Long enough for a busy machine to get the request to the service
    waits = [@events, {:repeat, ": ping\n"}]
    service = FakeService.start([waits, waits])
    model = [request_timeout: 500, max_retries: 1]
    session = start_model(context, service, model: model)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")
    # Much longer than it takes, so that it is over only if they never come.
    assert_receive {:closed, 1}, 5_000
    assert_receive {:closed, 2}, 5_000
    await(fn -> model_failed?(context) end)

    assert_receive {:shifu, _id, {:notice, {:retrying, {"main", 4}, :timeout}}}
    assert [%{outcome: :error, value: :timeout}] = all_finished(context)
  end

  test "a request whose process dies is sent again", context do
    service = FakeService.start([[@events, {:repeat, ": ping\n"}], says("again")])
    session = start_model(context, service)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:repeating, 1, _service}
    Process.exit(worker(context, {"main", 4}), :kill)
    assert_receive {:closed, 1}
    await(fn -> :run_finished in types(context) end)

    assert_receive {:shifu, _id, {:notice, {:retrying, {"main", 4}, {:exit, "killed"}}}}
    assert [%{outcome: :ok, value: %{text: "again"}}] = all_finished(context)
  end

  test "an answer that the loop can't use is a failed request", context do
    answers = [%{text: "hi", tools: "none"}, %{text: nil, tools: [%{args: %{}}]}, %{text: "ok"}]
    answers = start_supervised!({Agent, fn -> answers end})

    plugins = [{Model, retry_delay: 0, provider: {Sloppy, answers: answers}}, DefaultLoop]
    session = start(context, plugins: plugins)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> :run_finished in types(context) end)

    assert [
             {:invalid_output, [no_list], %{tools: "none"}},
             {:invalid_output, [_no_name | _more], %{text: nil, tools: [%{args: %{}}]}}
           ] = failures()

    assert [%{outcome: :ok, value: %{text: "ok", tools: []}}] = all_finished(context)

    assert no_list =~ "tools"
  end

  test "a model that insists on what fails is told to do something else", context do
    asks = asks_for([{"search", ~s({"q":"broken"})}])
    service = FakeService.start([asks, asks, asks, asks, says("I give up")])
    :ok = send_and_wait(start_model(context, service), "m1", "look")

    results = for %{"role" => "tool", "content" => content} <- messages(5), do: content
    assert [broken, broken, broken, "Not done.\nThe last 3 calls" <> _more] = results

    assert broken ==
             "Error: ** (RuntimeError) no index\n" <>
               "It broke, and part of it may have been done. Look before you do it again."
  end

  test "wrong options keep the Session from starting, and don't show a key", context do
    for model <- [[], [provider: {Shifu.Plugins.Model.OpenAI, base_url: "x", api_key: @key}]] do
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
    service = FakeService.start([slowly("one"), says("two")])
    session = start_model(context, service)
    :ok = send_and_wait(session, "m1", "first")
    assert_receive {:repeating, 1, service}
    :ok = send_on(session, "m2", "second")
    FakeService.stop(service)

    assert_receive {:request, 2, %{body: body}}

    assert [%{"content" => "first"}, %{"role" => "assistant"}, %{"content" => "second"}] =
             JSON.decode!(body)["messages"]
  end

  test "a stop ends the request and closes the connection", context do
    service = FakeService.start([[@events, {:repeat, ": ping\n"}]])
    session = start_model(context, service)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:repeating, 1, _service}
    :ok = Shifu.stop(session, "s1", :run)
    assert_receive {:closed, 1}
    await(fn -> :run_finished in types(context) end)
    assert %{outcome: :cancelled, value: nil} = finished(context)
    assert Shifu.status(session).run == nil
  end

  test "an answer that beats a stop stays, and starts no tools", context do
    [@events | answer] = asks_for([{"search", ~s({"q":"a"})}])
    service = FakeService.start([[@events, {:repeat, ": ping\n"} | answer], says("fine")])
    session = start_model(context, service)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:repeating, 1, service}

    # The stop is first in line, the answer comes before the thread gets to it
    pid = suspend(context)
    stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
    await(fn -> Process.info(pid, :message_queue_len) != {:message_queue_len, 0} end)
    FakeService.stop(service)
    await(fn -> elem(Process.info(pid, :message_queue_len), 1) >= 2 end)
    :ok = :sys.resume(pid)

    assert Task.await(stop) == :ok
    await(fn -> :run_finished in types(context) end)
    assert %{outcome: :ok, value: %{tools: [%{name: "search"}]}} = finished(context)
    assert Enum.count(types(context), &(&1 == :call_requested)) == 1

    :ok = send_and_wait(session, "m2", "go on")

    assert [_hi, %{"tool_calls" => [_search]}, result, %{"content" => "go on"}] = messages(2)
    assert %{"role" => "tool", "content" => "Cancelled.\nIt never started."} = result
  end

  test "a request goes on while the line reads the Tape again", context do
    service = FakeService.start([slowly("one")])
    session = start_model(context, service)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:repeating, 1, service}
    reread(context)
    FakeService.stop(service)
    await(fn -> :run_finished in types(context) end)
    assert %{outcome: :ok, value: %{text: "one"}} = finished(context)
    assert_received {:request, 1, _request}
  end

  test "a request is sent again after the Session was restarted", context do
    service = FakeService.start([[@events, {:repeat, ": ping\n"}], says("again")])
    session = start_model(context, service)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:repeating, 1, _service}
    :ok = Shifu.close_session(context.id)
    assert_receive {:closed, 1}

    start_model(context, service)
    await(fn -> :run_finished in types(context) end)

    # It is the same call, and says the same.
    assert [%{call_id: {"main", 4}, outcome: :ok, value: %{text: "again"}}] =
             all_finished(context)

    assert_receive {:request, 1, %{body: body}}
    assert_receive {:request, 2, %{body: ^body}}
  end

  test "failed requests are tried again, up to a point", context do
    broken = [@events, {:send, chunk(%{"content" => "hel"})}]
    error = [{:response, 500, []}, {:send, ~s({"error":"no"})}]
    service = FakeService.start([error, broken, [{:error, :econnrefused}], says("ok")])
    session = start_model(context, service, model: [max_retries: 2])
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> model_failed?(context) end)

    assert [{:http_status, 500, "no"}, :cut_off] = failures()
    assert [%{outcome: :error, value: {:connection, _reason}}] = all_finished(context)

    :ok = Shifu.append(session, "r1", DefaultLoop.retry_model())
    await(fn -> Enum.count(types(context), &(&1 == :run_finished)) == 2 end)
    assert %{outcome: :ok, value: %{text: "ok"}} = finished(context)
  end

  test "an answer that the service interrupts is asked for again, and its calls are not done",
       context do
    # DeepSeek
    text = interrupted(%{"content" => "hel"}, "insufficient_system_resource")
    call = %{"index" => 0, "id" => "c0", "function" => %{"name" => "run_tests"}}
    calls = interrupted(%{"tool_calls" => [call]}, "aborted")
    service = FakeService.start([text, calls, says("hello")])
    session = start_model(context, service)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> :run_finished in types(context) end)

    assert failures() == [
             {:unfinished_answer, "insufficient_system_resource"},
             {:unfinished_answer, "aborted"}
           ]

    assert [%{value: %{text: "hello"}}] = all_finished(context)

    refute_received {:job, _job}
  end

  test "the key is neither on the Tape nor in a snapshot or the log", context do
    log =
      capture_log(fn ->
        garbage = [@events, {:send, "nonsense"}, {:error, :closed}]
        denied = [{:response, 500, []}, {:send, "wrong key #{@key}"}]
        hangs = [@events, {:repeat, ": ping\n"}]
        service = FakeService.start([garbage, denied, hangs, hangs])
        session = start_model(context, service, snapshot_every: 1)
        :ok = send_and_wait(session, "m1", "hi")
        assert_receive {:repeating, 3, _service}
        crash(context)
        assert_receive {:repeating, 4, _service}
        :ok = Shifu.stop(session, "s1", :run)
        await(fn -> :run_finished in types(context) end)
        # What the log shows of a process that crashes with its state
        require Logger
        state = :sys.get_state(thread(context))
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
        service = FakeService.start([])

        provider =
          {Shifu.Plugins.Model.OpenAI, base_url: @url, api_key: broken, req_options: service}

        session =
          start(context, plugins: [{Model, retry_delay: 0, provider: provider}, DefaultLoop])

        :ok = send_and_wait(session, "m1", "hi")
        await(fn -> model_failed?(context) end)
      end)

    assert %{value: {:exit, text}} = finished(context)
    assert text == "** (RuntimeError) the function for :api_key broke with MatchError"
    assert log =~ text
    refute log =~ @key
  end

  # Of the tries that were not the last one. Subscribers hear of them, in this order.
  defp failures do
    receive do
      {:shifu, _id, {:notice, {:retrying, _call_id, reason}}} -> [reason | failures()]
    after
      0 -> []
    end
  end

  defp start_model(context, service, opts \\ []) do
    {model, opts} = Keyword.pop(opts, :model, [])
    {loop, opts} = Keyword.split(opts, [:model_params])

    provider =
      {Shifu.Plugins.Model.OpenAI,
       base_url: @url, api_key: &__MODULE__.key/0, req_options: service}

    plugins = [
      {Files, schema: @schema, test: self()},
      {Model, [retry_delay: 0, provider: provider] ++ model},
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

    [@events, {:send, chunk(%{"tool_calls" => calls}, "tool_calls")}, {:send, @done}]
  end

  defp says(text), do: [@events | answer(text)]
  defp slowly(text), do: [@events, {:repeat, ": ping\n"} | answer(text)]
  defp interrupted(delta, reason), do: [@events, {:send, chunk(delta, reason)}, {:send, @done}]
  defp answer(text), do: [{:send, chunk(%{"content" => text}, "stop")}, {:send, @done}]

  # An event as the service writes it
  defp chunk(delta, finish_reason \\ nil) do
    choice = %{"index" => 0, "delta" => delta, "finish_reason" => finish_reason}
    ["data: ", JSON.encode!(%{"choices" => [choice]}), "\n\n"]
  end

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
    assert_receive {:request, ^number, %{body: body}}
    JSON.decode!(body)["messages"]
  end

  defp finished(context), do: List.last(all_finished(context))

  defp all_finished(context),
    do: for(%{type: :call_finished, data: data} <- entries(context), do: data)
end
