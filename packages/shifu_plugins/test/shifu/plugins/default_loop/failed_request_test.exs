defmodule Shifu.Plugins.DefaultLoop.FailedRequestTest do
  @moduledoc "When a model request that failed is sent again, and when not."

  use Shifu.SessionCase, async: true

  import Shifu.ModelCase

  alias Shifu.FakeService
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model

  test "a wrong key is tried once, whatever the service", context do
    for provider <- [Model.OpenAI, Model.OpenAI.Responses, Model.Anthropic] do
      context = %{context | id: "#{context.id} #{provider}"}
      # One more request would fail the test.
      service = FakeService.start([[{:response, 401, []}, {:send, "wrong key"}]])
      options = [base_url: "http://model.test/v1", req_options: service]

      session =
        start(context,
          plugins: [{Model, retry_delay: 0, provider: {provider, options}}, DefaultLoop]
        )

      :ok = send_and_wait(session, "m1", "hi")
      await(fn -> model_failed?(context) end)

      assert [%{value: {:no_retry, {:http_status, 401, "wrong key"}}}] = finished(context)
      assert_received {:request, 1, _request}
      :ok = Shifu.close_session(context.id)
    end
  end

  test "any tool can say that it is no use, and is not asked again", context do
    session = start(context, [], [{:error, {:no_retry, :wrong_key}}, answer("hello")])
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> model_failed?(context) end)
    assert [%{outcome: :error, value: {:no_retry, :wrong_key}}] = finished(context)

    :ok = Shifu.append(session, "r1", DefaultLoop.retry_model())
    await(fn -> Enum.count(types(context), &(&1 == :run_finished)) == 2 end)
    assert [_failed, %{outcome: :ok, value: %{text: "hello"}}] = finished(context)
  end

  test "a request that fails twice and then succeeds is one call with one outcome", context do
    results = [{:error, {:retry_after, 50, :rate_limit}}, {:error, :cut_off}, answer("hello")]
    session = start(context, [retry_delay: 1], results)
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> :run_finished in types(context) end)

    assert types(context) == [
             :run_started,
             :input_received,
             :call_requested,
             :call_finished,
             :run_finished
           ]

    assert [%{outcome: :ok, value: %{text: "hello"}}] = finished(context)
    [requested, ended] = Enum.slice(entries(context), 2, 2)
    assert DateTime.diff(ended.written_at, requested.written_at, :millisecond) >= 50

    for reason <- [{:retry_after, 50, :rate_limit}, :cut_off],
        do: assert_received({:shifu, _id, {:notice, {:retrying, {"main", 4}, ^reason}}})
  end

  test "a service that wants a longer wait than allowed is not asked again", context do
    later = {:error, {:retry_after, 60_001, :rate_limit}}
    session = start(context, [max_retry_delay: 60_000], [later])
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> model_failed?(context) end)
    assert [%{outcome: :error, value: {:retry_after, 60_001, :rate_limit}}] = finished(context)
  end

  describe "during the wait" do
    setup context do
      opts = [retry_delay: 60_000]
      session = start(context, opts, [{:error, :cut_off}, answer("hello")])
      :ok = Shifu.subscribe(session)
      :ok = send_and_wait(session, "m1", "hi")
      assert_receive {:shifu, _id, {:notice, {:retrying, {"main", 4}, :cut_off}}}
      _state = rest(context)
      assert %{wait: :calls, calls: %{{"main", 4} => _request}} = Shifu.status(session)
      %{session: session, opts: opts}
    end

    test "a stop ends the Run at once, and the next input is asked about", context do
      :ok = Shifu.stop(context.session, "s1", :run)
      await(fn -> :run_finished in types(context) end)
      assert [%{outcome: :cancelled}] = finished(context)

      :ok = send_and_wait(context.session, "m2", "again")
      await(fn -> length(finished(context)) == 2 end)
      assert %{outcome: :ok} = List.last(finished(context))
    end

    test "the Session can be closed, and sends it at once when it is back", context do
      :ok = Shifu.close_session(context.id)
      assert thread(context) == nil

      start(context, context.opts, [answer("hello")])
      await(fn -> :run_finished in types(context) end)
      assert [%{call_id: {"main", 4}, outcome: :ok}] = finished(context)
    end

    test "a new input waits as well", context do
      :ok = send_on(context.session, "m2", "are you there?")
      _state = rest(context)
      assert %{wait: :calls} = Shifu.status(context.session)
      assert finished(context) == []
      assert Enum.count(types(context), &(&1 == :call_requested)) == 1
    end
  end

  # A Session with the loop and a model that returns these results, one by one.
  defp start(context, opts, results) do
    results = start_supervised!({Agent, fn -> results end}, id: make_ref())
    next = fn _args, _context -> Agent.get_and_update(results, &{hd(&1), tl(&1)}) end
    model = [run: next, output_schema: DefaultLoop.answer_schema()] ++ opts
    start(context, plugins: [DefaultLoop], toolbox: %{"model" => model})
  end

  defp answer(text), do: {:ok, %{text: text}}

  defp finished(context),
    do: for(%{type: :call_finished, data: data} <- entries(context), do: data)
end
