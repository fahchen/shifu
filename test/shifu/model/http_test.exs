defmodule Shifu.Model.HTTPTest do
  use ExUnit.Case, async: true

  import Shifu.FakeService, only: [respond: 3, stream: 0]

  alias Shifu.FakeService
  alias Shifu.Model.HTTP

  test "posts JSON with the supplied headers" do
    service = FakeService.start([[stream(), {:send, "ok"}]])
    service = %{service | url: service.url <> "/v1/x"}
    assert post(service, [{"authorization", "Bearer k"}]) == {:ok, "ok"}

    assert_receive {:request, 1, request}
    assert %{method: "POST", path: "/v1/x", body: "{}", headers: headers} = request
    assert %{"authorization" => "Bearer k", "content-type" => "application/json"} = headers
    refute is_map_key(headers, "accept-encoding")
  end

  test "reads response body chunks as they arrive" do
    pieces = for number <- 1..500, do: "#{number} "

    chunks = Enum.map(pieces, &{:send, &1})

    service =
      FakeService.start([Enum.concat([[stream()], chunks, [{:trailers, [{"x-checksum", "1"}]}]])])

    assert post(service) == {:ok, Enum.join(pieces)}
  end

  test "halts the stream once the caller has enough" do
    service = FakeService.start([[stream(), {:repeat, "a"}]])

    enough = fn piece, acc ->
      acc = acc <> piece
      {if(byte_size(acc) < 4, do: :cont, else: :halt), acc}
    end

    assert {:ok, "aaaa" <> _more} = post(service, [], [], enough)
    assert_receive {:closed, 1}
  end

  test "does not block another request while one response is being read" do
    service = FakeService.start([[stream(), {:repeat, "a"}], [stream(), {:send, "b"}]])
    test = self()

    first =
      spawn(fn ->
        result =
          post(service, [], [], fn piece, acc ->
            send(test, {:piece, piece})
            receive do: (:finish -> {:halt, acc <> piece})
          end)

        send(test, {:result, result})
      end)

    assert_receive {:piece, "a"}
    assert post(service) == {:ok, "b"}
    send(first, :finish)
    assert_receive {:result, {:ok, "a"}}
  end

  test "cancels the response when the caller is killed" do
    for script <- [[:until_closed], [stream(), {:repeat, "a"}]] do
      service = FakeService.start([script])
      pid = spawn(fn -> post(service) end)
      assert_receive {:request, 1, _request}
      Process.exit(pid, :kill)
      assert_receive {:closed, 1}
    end
  end

  test "Req options reach the request and unknown options are refused" do
    for {key, value} <- [
          receive_timeout: 1_000,
          connect_options: [timeout: 1_000],
          finch: [conn_max_idle_time: 1_000]
        ] do
      service = FakeService.start([[stream(), {:send, "ok"}]])
      assert post(service, [], [{key, value}]) == {:ok, "ok"}
      assert_receive {:request, 1, %{options: options}}

      case key do
        :finch ->
          assert Keyword.get(options.finch, :conn_max_idle_time) == value[:conn_max_idle_time]

        _other ->
          assert Map.get(options, key) == value
      end
    end

    assert_raise ArgumentError, ~r/unknown option :timeout/, fn -> HTTP.new(timeout: 1) end
  end

  describe "an error" do
    test "has the status and body" do
      for {status, body, headers} <- [
            {429, "slower", []},
            {500, "", []},
            {503, "later", []}
          ] do
        service = FakeService.start([[respond(status, body, headers)]])
        assert post(service) == {:error, {:http_status, status, body}, ""}
        assert_receive {:request, 1, _request}
        refute_received {:request, 2, _request}
      end
    end

    test "keeps a partial error body if the response fails" do
      service =
        FakeService.start([[FakeService.stream(500, []), {:send, "no"}, {:error, :closed}]])

      assert post(service) == {:error, {:http_status, 500, "no"}, ""}
    end

    test "does not follow a redirect" do
      service = FakeService.start([[respond(307, "", [{"location", "https://elsewhere.test"}])]])
      assert post(service) == {:error, {:no_retry, {:http_status, 307, ""}}, ""}
    end

    test "includes pieces received before the service fails" do
      service = FakeService.start([[stream(), {:send, "a"}, {:error, :closed}]])
      assert post(service) == {:error, {:connection, :closed}, "a"}
    end

    test "maps a transport timeout" do
      service = FakeService.start([[{:error, :timeout}]])
      assert post(service) == {:error, {:connection, :timeout}, ""}
    end

    test "rejects invalid header values without revealing them" do
      for value <- ["“secret”", "se\r\ncret", <<255>>, nil] do
        assert post("http://example.test", [{"x-token", value}]) ==
                 {:error, {:no_retry, {:connection, {:invalid_header, "x-token"}}}, ""}
      end
    end

    test "returns a connection error from Req" do
      service = FakeService.start([[{:error, :econnrefused}]])
      assert post(service) == {:error, {:connection, :econnrefused}, ""}
    end
  end

  defp post(url, headers \\ [], opts \\ [], fun \\ &{:cont, &2 <> &1}) do
    {url, opts} =
      case url do
        %{url: url, options: options} -> {url, Keyword.merge(options, opts)}
        url -> {url, opts}
      end

    HTTP.post(url, headers, "{}", opts, "", fun)
  end
end
