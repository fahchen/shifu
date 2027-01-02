defmodule Shifu.Plugins.Model.HTTPTest do
  use ExUnit.Case, async: true

  alias Shifu.FakeService
  alias Shifu.Plugins.Model.HTTP

  @url "http://service.test/v1/x"
  @ok {:response, 200, []}

  test "posts JSON with the supplied headers" do
    service = FakeService.start([[@ok, {:send, "ok"}]])
    assert post(service, [{"authorization", "Bearer k"}]) == {:ok, "ok"}

    assert_receive {:request, 1, request}
    assert %{method: :post, url: @url, body: "{}", headers: headers} = request
    assert %{"authorization" => ["Bearer k"], "content-type" => ["application/json"]} = headers
    refute is_map_key(headers, "accept-encoding")
  end

  test "reads response body chunks as they arrive" do
    pieces = for number <- 1..500, do: "#{number} "
    sends = for piece <- pieces, do: {:send, piece}
    service = FakeService.start([[@ok | sends] ++ [{:trailers, [{"x-checksum", "1"}]}]])
    test = self()

    each = fn piece, acc ->
      send(test, {:piece, piece})
      {:cont, acc <> piece}
    end

    assert post(service, [], [], each) == {:ok, Enum.join(pieces)}
    for piece <- pieces, do: assert_received({:piece, ^piece})
  end

  test "halts the stream once the caller has enough" do
    service = FakeService.start([[@ok, {:repeat, "a"}]])

    enough = fn piece, acc ->
      acc = acc <> piece
      {if(byte_size(acc) < 4, do: :cont, else: :halt), acc}
    end

    assert post(service, [], [], enough) == {:ok, "aaaa"}
    assert_receive {:closed, 1}
  end

  test "does not block another request while one response is being read" do
    service = FakeService.start([[@ok, {:repeat, "a"}], [@ok, {:send, "b"}]])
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

  describe "with the retries of Req, a request" do
    @retry [retry: :transient, retry_delay: 0, retry_log_level: false]

    test "starts from the beginning each time" do
      later = {:response, 503, []}

      service =
        FakeService.start([
          [{:error, :econnrefused}],
          [later, {:send, "later"}],
          [later, {:send, "la"}, {:error, :closed}],
          [@ok, {:send, "o"}, {:send, "k"}]
        ])

      assert post(service, [], @retry) == {:ok, "ok"}
    end

    test "fails with what the last try got" do
      busy = [{:response, 503, []}, {:send, "busy"}]
      service = FakeService.start([busy, busy, busy, [{:error, :econnrefused}]])
      assert post(service, [], @retry) == {:error, {:connection, :econnrefused}, ""}
    end

    test "is not sent again once a piece was seen" do
      service = FakeService.start([[@ok, {:send, "a"}, {:error, :closed}]])
      assert post(service, [], @retry) == {:error, {:connection, :closed}, "a"}
    end
  end

  test "cancels the response when the caller is killed" do
    for wait <- [:until_closed, {:repeat, "a"}] do
      service = FakeService.start([[@ok, wait]])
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
      service = FakeService.start([[@ok, {:send, "ok"}]])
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
        service = FakeService.start([[{:response, status, headers}, {:send, body}]])
        assert post(service) == {:error, {:http_status, status, body}, ""}
      end
    end

    test "keeps only the start of a long error body" do
      body = String.duplicate("x", 9_000)
      service = FakeService.start([[{:response, 500, []}, {:send, body}]])
      assert post(service) == {:error, {:http_status, 500, String.duplicate("x", 8_000)}, ""}
    end

    test "keeps a partial error body if the response fails" do
      service = FakeService.start([[{:response, 500, []}, {:send, "no"}, {:error, :closed}]])
      assert post(service) == {:error, {:http_status, 500, "no"}, ""}
    end

    # What the fake service can't show: that `Req` gives back what came in before.
    test "keeps what a real connection brought before it broke" do
      ok = "HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\n"
      no = "HTTP/1.1 401 No\r\ncontent-length: 9\r\n\r\n"

      assert post_to_socket([ok, "a"]) == {:error, {:connection, :closed}, "a"}
      assert post_to_socket([no, "a"]) == {:error, {:no_retry, {:http_status, 401, "a"}}, ""}
      # Nobody hears of the status before there is a piece of the body.
      assert post_to_socket([no]) == {:error, {:connection, :closed}, ""}
    end

    test "does not follow a redirect" do
      service = FakeService.start([[{:response, 307, [{"location", "https://elsewhere.test"}]}]])
      assert post(service) == {:error, {:no_retry, {:http_status, 307, ""}}, ""}
    end

    test "includes pieces received before the service fails" do
      service = FakeService.start([[@ok, {:send, "a"}, {:error, :closed}]])
      assert post(service) == {:error, {:connection, :closed}, "a"}
    end

    test "maps a transport timeout" do
      service = FakeService.start([[{:error, :timeout}]])
      assert post(service) == {:error, {:connection, :timeout}, ""}
    end

    test "rejects invalid header values without revealing them" do
      for value <- ["“secret”", "se\r\ncret", <<255>>, nil] do
        assert post(FakeService.start([]), [{"x-token", value}]) ==
                 {:error, {:no_retry, {:connection, {:invalid_header, "x-token"}}}, ""}
      end
    end

    test "returns a connection error from Req" do
      service = FakeService.start([[{:error, :econnrefused}]])
      assert post(service) == {:error, {:connection, :econnrefused}, ""}
    end
  end

  # A service that says this and hangs up.
  defp post_to_socket(answer) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)

    service =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listen)
        {:ok, _request} = :gen_tcp.recv(socket, 0)
        :ok = :gen_tcp.send(socket, answer)
        :gen_tcp.close(socket)
      end)

    result = HTTP.post("http://127.0.0.1:#{port}", [], "{}", [], "", &{:cont, &2 <> &1})
    Task.await(service)
    result
  end

  defp post(service, headers \\ [], opts \\ [], fun \\ &{:cont, &2 <> &1}),
    do: HTTP.post(@url, headers, "{}", Keyword.merge(service, opts), "", fun)
end
