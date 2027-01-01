defmodule Shifu.Plugins.Model.FailureTest do
  @moduledoc "What an error of a service means for the same request, with every provider."

  use ExUnit.Case, async: true

  alias Shifu.FakeService
  alias Shifu.Plugins.Model.Anthropic
  alias Shifu.Plugins.Model.OpenAI

  @events {:response, 200, [{"content-type", "text/event-stream"}]}
  @providers [OpenAI, OpenAI.Responses, Anthropic]

  for provider <- @providers do
    describe "#{inspect(provider)}" do
      @describetag provider: provider

      test "says that a wrong request is no use", %{provider: provider} do
        for status <- [307, 400, 401, 402, 403, 404, 413, 422] do
          assert ask(provider, respond(status, "no")) ==
                   {:error, {:no_retry, {:http_status, status, "no"}}}
        end
      end

      test "says nothing about what may soon be over", %{provider: provider} do
        for status <- [408, 409, 425, 429, 500, 502, 503, 504, 529] do
          assert ask(provider, respond(status, "later")) ==
                   {:error, {:http_status, status, "later"}}
        end

        assert ask(provider, [{:error, :timeout}]) == {:error, {:connection, :timeout}}
        assert ask(provider, [@events]) == {:error, :not_a_stream}
      end

      test "says how long the service wants to be left alone", %{provider: provider} do
        for {headers, ms} <- [
              {[{"retry-after", "7"}], 7_000},
              {[{"retry-after-ms", "1500"}, {"retry-after", "7"}], 1_500},
              {[{"retry-after-ms", "soon"}, {"retry-after", "7"}], 7_000}
            ] do
          assert ask(provider, respond(429, "slower", headers)) ==
                   {:error, {:retry_after, ms, {:http_status, 429, "slower"}}}
        end

        at = DateTime.add(DateTime.utc_now(), 60)
        date = Calendar.strftime(at, "%a, %d %b %Y %H:%M:%S GMT")

        assert {:error, {:retry_after, ms, {:http_status, 503, "slower"}}} =
                 ask(provider, respond(503, "slower", [{"retry-after", date}]))

        assert ms in 50_000..60_000
      end

      test "leaves out a wait that makes no sense", %{provider: provider} do
        for value <- ["0", "-1", "1.5", "soon", "Wed, 21 Oct 2015 07:28:00 GMT"] do
          assert ask(provider, respond(429, "slower", [{"retry-after", value}])) ==
                   {:error, {:http_status, 429, "slower"}}
        end
      end

      test "believes the service more than the status", %{provider: provider} do
        no = [{"x-should-retry", "false"}, {"retry-after", "7"}]

        assert ask(provider, respond(500, "", no)) ==
                 {:error, {:no_retry, {:http_status, 500, ""}}}

        assert ask(provider, respond(400, "", [{"x-should-retry", "true"}])) ==
                 {:error, {:http_status, 400, ""}}
      end

      test "tells an account without money from a rate limit", %{provider: provider} do
        for error <- [
              %{"type" => "insufficient_quota", "code" => "credit_balance_exhausted"},
              %{
                "type" => "rate_limit_error",
                "details" => %{"error_code" => "enforced_spend_limit_reached"}
              }
            ] do
          body = JSON.encode!(%{"error" => error})
          expected = {:error, {:no_retry, {:http_status, 429, error}}}
          assert ask(provider, respond(429, body)) == expected
          assert ask(provider, respond(429, body, [{"retry-after", "7"}])) == expected
          assert in_stream(provider, error) == {:error, {:no_retry, {:service, error}}}
        end

        error = %{"type" => "rate_limit_error", "code" => "slow_down", "details" => nil}

        assert ask(provider, respond(429, JSON.encode!(%{"error" => error}))) ==
                 {:error, {:http_status, 429, error}}
      end

      test "tells them apart in the middle of an answer, too", %{provider: provider} do
        for error <- [
              %{"type" => "invalid_request_error"},
              %{"code" => "context_length_exceeded"},
              # vLLM
              %{"type" => "BadRequestError", "code" => 400}
            ],
            do: assert(in_stream(provider, error) == {:error, {:no_retry, {:service, error}}})

        for error <- [
              %{"type" => "overloaded_error"},
              %{"code" => "server_error"},
              %{"code" => 429},
              %{"code" => 500},
              "out of memory"
            ],
            do: assert(in_stream(provider, error) == {:error, {:service, error}})
      end

      test "says that a function without a key is no use", %{provider: provider} do
        assert ask_service(provider, FakeService.start([]), api_key: fn -> nil end) ==
                 {:error, {:no_retry, :invalid_api_key}}
      end
    end
  end

  defp in_stream(provider, error),
    do: ask(provider, [@events, {:send, event(provider, JSON.encode!(error))}])

  # How each service sends an error once the answer has begun.
  defp event(OpenAI, error), do: ~s(data: {"error":#{error}}\n\n)

  defp event(OpenAI.Responses, error) do
    "event: response.failed\n" <>
      ~s(data: {"type":"response.failed","response":{"status":"failed","error":#{error}}}\n\n)
  end

  defp event(Anthropic, error),
    do: ~s(event: error\ndata: {"type":"error","error":#{error}}\n\n)

  defp respond(status, body, headers \\ []), do: [{:response, status, headers}, {:send, body}]

  defp ask(provider, answer, opts \\ []) do
    service = FakeService.start([answer])
    ask_service(provider, service, opts)
  end

  defp ask_service(provider, service, opts) do
    config = provider.init([base_url: "http://model.test/v1", req_options: service] ++ opts)
    request = %{params: %{}, system: nil, tools: [], messages: [{:user, "hi"}]}
    provider.request(request, fn _output -> :ok end, config)
  end
end
