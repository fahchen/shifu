defmodule Shifu.Model.HTTPTest do
  # One test kills the client that all requests share.
  use ExUnit.Case, async: false

  import Shifu.FakeService, only: [respond: 3, stream: 0]

  alias Shifu.FakeService
  alias Shifu.Model.HTTP

  @opts %{connect_timeout: 5_000, idle_timeout: 5_000, ssl: []}
  @chunked {:send, "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n"}

  test "posts JSON on a connection of its own" do
    url = FakeService.start([[stream(), {:send, "ok"}]])
    assert post(url <> "/v1/x", [{"authorization", "Bearer k"}]) == {:ok, "ok"}

    assert_receive {:request, 1, request}
    assert %{method: "POST", path: "/v1/x", body: "{}", headers: headers} = request
    assert %{"authorization" => "Bearer k", "content-type" => "application/json"} = headers
    assert headers["connection"] == "close"
  end

  test "reads chunks, however many there are" do
    pieces = for number <- 1..500, do: "#{number} "
    chunks = Enum.map(pieces, &chunk/1)

    for steps <- [[{:send, chunks}], Enum.map(chunks, &{:send, &1})] do
      url = FakeService.start([Enum.concat([[@chunked], steps, [{:send, "0\r\n\r\n"}]])])
      assert post(url) == {:ok, Enum.join(pieces)}
    end
  end

  test "gets the pieces as they come in, and closes the connection when it has seen enough" do
    url = FakeService.start([[stream(), {:repeat, "a"}]])

    enough = fn piece, acc ->
      acc = acc <> piece
      {if(byte_size(acc) < 4, do: :cont, else: :halt), acc}
    end

    assert {:ok, "aaaa" <> _more} = post(url, [], @opts, enough)
    assert_receive {:closed, 1}
  end

  test "closes the connection when the caller is killed" do
    # Before anything came in, and in the middle of the answer
    for script <- [[:until_closed], [stream(), {:repeat, "a"}]] do
      url = FakeService.start([script])
      pid = spawn(fn -> post(url) end)
      assert_receive {:request, 1, _request}
      Process.exit(pid, :kill)
      assert_receive {:closed, 1}
    end
  end

  test "doesn't wait for another answer from the same service" do
    url = FakeService.start([[stream(), {:repeat, "a"}], [stream(), {:send, "b"}]])
    first = spawn_post(url)
    # The client reuses a connection only after an answer has started
    assert_receive {:piece, "a" <> _more}
    assert post(url) == {:ok, "b"}
    Process.exit(first, :kill)
  end

  describe "an error" do
    test "has the status and the body" do
      # Not tried again, although the service asks for it
      for {status, headers} <- [{401, ""}, {404, ""}, {503, "retry-after: 1\r\n"}] do
        url = FakeService.start([[respond(status, "no", headers)]])
        assert post(url) == {:error, {:http_status, status, "no"}, ""}
        assert_receive {:request, 1, _request}
      end
    end

    test "is a redirect, so the key doesn't go elsewhere" do
      other = FakeService.start([[stream()]])
      url = FakeService.start([[respond(307, "", "location: #{other}\r\n")]])
      assert post(url) == {:error, {:http_status, 307, ""}, ""}
    end

    test "comes with what there was" do
      url = FakeService.start([[@chunked, {:repeat, chunk("a")}, {:send, "5\r\nde"}]])
      spawn_post(url)
      assert_receive {:piece, "a" <> _more}
      assert_receive {:repeating, 1, service}
      FakeService.stop(service)
      assert_receive {:result, {:error, {:connection, _reason}, "a" <> _more}}
    end

    test "is a service that says nothing" do
      url = FakeService.start([[stream(), :until_closed]])
      assert post(url, [], %{@opts | idle_timeout: 50}) == {:error, :idle_timeout, ""}
      assert_receive {:closed, 1}
    end

    test "is a header that can't be sent, without its value" do
      for value <- ["“secret”", "se\r\ncret", <<255>>, nil] do
        assert post("http://localhost:1", [{"x-token", value}]) ==
                 {:error, {:connection, {:invalid_header, "x-token"}}, ""}
      end
    end

    test "is no connection" do
      url = FakeService.start([[]])
      assert {:error, {:connection, _reason}, ""} = post(url)

      assert post("http://localhost:1") ==
               {:error, {:connection, {:failed_connect, :econnrefused}}, ""}

      assert {:error, {:connection, _reason}, ""} = post("localhost")
    end

    test "doesn't show the request if the client breaks" do
      :inets.start(:httpc, profile: :shifu)
      client = Process.whereis(:httpc_shifu)
      :ok = :sys.suspend(client)
      spawn_post("http://localhost:1")
      wait_for_request(client)
      Process.exit(client, :kill)
      assert_receive {:result, {:error, {:connection, :client_not_running}, ""}}
    end
  end

  describe "TLS" do
    setup do
      keys = [digest: :sha256, key: {:namedCurve, :secp256r1}]
      name = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}
      chain = %{root: keys, intermediates: [], peer: [{:extensions, [name]} | keys]}

      %{server_config: server, client_config: client} =
        :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

      url = FakeService.start([[stream(), {:send, "ok"}]], tls: server)
      %{url: url, trusted: client[:cacerts]}
    end

    test "works with a certificate that is trusted", %{url: url, trusted: trusted} do
      assert post(url, [], %{@opts | ssl: [cacerts: trusted]}) == {:ok, "ok"}
    end

    @tag :capture_log
    test "refuses any other", %{url: url, trusted: trusted} do
      assert inspect(post(url)) =~ "unknown_ca"

      other = String.replace(url, "localhost", "127.0.0.1")
      trusting = %{@opts | ssl: [cacerts: trusted]}
      assert inspect(post(other, [], trusting)) =~ "hostname_check_failed"
    end
  end

  defp post(url, headers \\ [], opts \\ @opts, fun \\ &{:cont, &2 <> &1}),
    do: HTTP.post(url, headers, "{}", opts, "", fun)

  # Tells the test about each piece and the result.
  defp spawn_post(url) do
    test = self()

    spawn(fn ->
      result =
        post(url, [], @opts, fn piece, acc ->
          send(test, {:piece, piece})
          {:cont, acc <> piece}
        end)

      send(test, {:result, result})
    end)
  end

  defp chunk(piece), do: [Integer.to_string(byte_size(piece), 16), "\r\n", piece, "\r\n"]

  # Other messages may come first, to cancel the requests of earlier tests.
  defp wait_for_request(client) do
    {:messages, messages} = Process.info(client, :messages)

    if not Enum.any?(messages, &match?({:"$gen_call", _from, {:request, _request}}, &1)),
      do: wait_for_request(client)
  end
end
