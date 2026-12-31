defmodule Shifu.DefaultLoop.FailedRequestTest do
  @moduledoc "When a model request that failed is sent again, and when not."

  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.FakeService
  alias Shifu.Fold
  alias Shifu.Model
  alias Shifu.Session

  describe "the wait before the next request" do
    test "is 2, 4 and 8 seconds by default" do
      assert_waits([], [:cut_off, :timeout, :lost], [2_000, 4_000, 8_000])
    end

    test "starts with what is configured, and ends at the longest" do
      reasons = List.duplicate(:cut_off, 6)
      opts = [retry_delay: 5_000, max_retry_delay: 30_000, max_retries: 9]
      assert_waits(opts, reasons, [5_000, 10_000, 20_000, 30_000, 30_000, 30_000])

      # Whoever asks for a longer one gets it.
      assert_waits([retry_delay: 90_000], [:cut_off, :cut_off], [90_000, 90_000])
    end

    test "is none if none is configured" do
      session = failed([retry_delay: 0], [:cut_off, :cut_off, :cut_off])
      assert {:ok, [%{data: %{tool: "model"}}]} = next(session)
    end

    test "is as long as the tool says, but not shorter than usual" do
      slower = {:retry_after, 7_000, :rate_limit}
      assert_waits([], [slower, slower, slower], [7_000, 7_000, 8_000])
      assert_waits([retry_delay: 0], [slower], [7_000])
      assert_waits([], [{:retry_after, 60_000, :rate_limit}], [60_000])
    end
  end

  describe "a request is not sent again" do
    test "if the tool says that it is no use" do
      for reasons <- [[{:no_retry, :wrong_key}], [:cut_off, {:no_retry, :wrong_key}]] do
        session = failed([], reasons)
        assert next(session) == {:wait, :model_failed}
        retry = Fold.apply_entries(session, [DefaultLoop], [DefaultLoop.retry_model()])
        assert {:ok, [%{data: %{tool: "model"}}]} = next(retry)
      end
    end

    test "if the tool wants a longer wait than allowed" do
      reason = {:retry_after, 60_001, :rate_limit}
      assert next(failed([], [reason])) == {:wait, :model_failed}
      assert_waits([max_retry_delay: 120_000], [reason], [60_001])
    end
  end

  test "a wrong key is tried once, whatever the service", context do
    for provider <- [Model.OpenAI, Model.OpenAI.Responses, Model.Anthropic] do
      context = %{context | id: "#{context.id} #{provider}"}
      # One more request would fail the test.
      service = FakeService.start([[{:response, 401, []}, {:send, "wrong key"}]])
      options = [base_url: "http://model.test/v1", req_options: service]
      plugins = [{Model, provider: {provider, options}}, {DefaultLoop, retry_delay: 1}]
      session = start(context, plugins: plugins)
      :ok = send_and_wait(session, "m1", "hi")
      await(fn -> Shifu.status(session)[:wait] == :model_failed end)

      assert [%{value: {:no_retry, {:http_status, 401, "wrong key"}}}] = finished(context)
      assert_received {:request, 1, _request}
      :ok = Shifu.close_session(context.id)
    end
  end

  test "any tool can say that it is no use, and is not asked again", context do
    session = start(context, [], [{:error, {:no_retry, :wrong_key}}, answer("hello")])
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> Shifu.status(session)[:wait] == :model_failed end)
    assert [%{outcome: :error, value: {:no_retry, :wrong_key}}] = finished(context)

    :ok = Shifu.append(session, "r1", DefaultLoop.retry_model())
    await(fn -> :run_finished in types(context) end)
    assert [_failed, %{outcome: :ok, value: %{text: "hello"}}] = finished(context)
  end

  test "a request is sent again by itself once the wait is over", context do
    later = {:error, {:retry_after, 50, :rate_limit}}
    session = start(context, [retry_delay: 1], [later, {:error, :cut_off}, answer("hello")])
    :ok = send_and_wait(session, "m1", "hi")
    await(fn -> :run_finished in types(context) end)

    assert [:input_received, :call_requested, :call_finished, :call_requested | _more] =
             types(context)

    [failed, again] = Enum.slice(entries(context), 2, 2)
    assert DateTime.diff(again.written_at, failed.written_at, :millisecond) >= 49
    assert length(finished(context)) == 3
  end

  describe "during the wait" do
    setup context do
      opts = [retry_delay: 60_000]
      session = start(context, opts, [{:error, :cut_off}, answer("hello")])
      :ok = send_and_wait(session, "m1", "hi")
      await(fn -> Shifu.status(session)[:wait] == :retry_delay end)
      %{session: session, opts: opts}
    end

    test "a stop ends the Run at once, and the next input is asked about", context do
      :ok = Shifu.stop(context.session, "s1", :run)
      await(fn -> :run_finished in types(context) end)
      assert length(finished(context)) == 1

      :ok = send_and_wait(context.session, "m2", "again")
      await(fn -> length(finished(context)) == 2 end)
      assert %{outcome: :ok} = List.last(finished(context))
    end

    test "the Session can be closed, and goes on waiting when it is back", context do
      :ok = Shifu.close_session(context.id)
      assert pid(context) == nil

      session = start(context, context.opts, [answer("hello")])
      await(fn -> Shifu.status(session)[:wait] == :retry_delay end)
      assert length(finished(context)) == 1

      :ok = Shifu.append(session, "r1", DefaultLoop.retry_model())
      await(fn -> :run_finished in types(context) end)
    end

    test "a new input waits as well", context do
      :ok = send_and_wait(context.session, "m2", "are you there?")
      # The loop has been asked again once it says what it waits for.
      await(fn -> Shifu.status(context.session)[:wait] == :retry_delay end)
      assert length(finished(context)) == 1
    end
  end

  # A Session with the loop and a model that returns these results, one by one.
  defp start(context, opts, results) do
    results = start_supervised!({Agent, fn -> results end}, id: make_ref())
    next = fn _args, _context -> Agent.get_and_update(results, &{hd(&1), tl(&1)}) end
    model = [run: next, internal: true, output_schema: DefaultLoop.answer_schema()]
    start(context, plugins: [{DefaultLoop, opts}], toolbox: %{"model" => model})
  end

  defp answer(text), do: {:ok, %{text: text}}

  defp finished(context),
    do: for(%{type: :call_finished, data: data} <- entries(context), do: data)

  # Whether this is the wait after each of these errors, less what is over of it.
  defp assert_waits(opts, reasons, expected) do
    for {longest, count} <- Enum.with_index(expected, 1) do
      assert {:wait, :retry_delay, [after: wait]} = next(failed(opts, Enum.take(reasons, count)))
      assert wait in (longest - 900)..longest//1
    end
  end

  defp failed(opts, reasons) do
    session =
      Fold.apply_entries(Fold.new([{DefaultLoop, opts}]), [DefaultLoop], [
        Entry.input_received("m1", "hi")
      ])

    Enum.reduce(reasons, session, fn reason, session ->
      session = Fold.apply_entries(session, [DefaultLoop], [request()])
      failure = Entry.call_finished({"main", session.number}, :error, reason)
      Fold.apply_entries(session, [DefaultLoop], [failure], DateTime.utc_now())
    end)
  end

  defp request, do: Entry.call_requested("model", %{}, source: DefaultLoop)
  defp next(session), do: session |> Session.view(DefaultLoop) |> DefaultLoop.propose()
end
