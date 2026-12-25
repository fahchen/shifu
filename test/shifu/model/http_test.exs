defmodule Shifu.Model.HTTPTest do
  use ExUnit.Case, async: true

  import Shifu.FakeService, only: [respond: 3, stream: 0]

  alias Shifu.FakeService
  alias Shifu.Model.HTTP

  @chunked {:send, "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n"}

  test "posts JSON" do
    url = FakeService.start([[stream(), {:send, "ok"}]])
    assert post(url <> "/v1/x", [{"authorization", "Bearer k"}]) == {:ok, "ok"}

    assert_receive {:request, 1, request}
    assert %{method: "POST", path: "/v1/x", body: "{}", headers: headers} = request
    assert %{"authorization" => "Bearer k", "content-type" => "application/json"} = headers
    # The pieces are read as they come, so nothing may be compressed
    refute is_map_key(headers, "accept-encoding")
  end

  test "reads chunks, however many there are" do
    pieces = for number <- 1..500, do: "#{number} "
    chunks = Enum.map(pieces, &chunk/1)

    for steps <- [[{:send, chunks}], Enum.map(chunks, &{:send, &1})] do
      url =
        FakeService.start([
          Enum.concat([[@chunked], steps, [{:send, "0\r\nx-checksum: 1\r\n\r\n"}]])
        ])

      assert post(url) == {:ok, Enum.join(pieces)}
    end
  end

  test "gets the pieces as they come in, and closes the connection when it has seen enough" do
    url = FakeService.start([[stream(), {:repeat, "a"}]])

    enough = fn piece, acc ->
      acc = acc <> piece
      {if(byte_size(acc) < 4, do: :cont, else: :halt), acc}
    end

    assert {:ok, "aaaa" <> _more} = post(url, [], [], enough)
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
    assert_receive {:piece, "a" <> _more}
    assert post(url) == {:ok, "b"}
    Process.exit(first, :kill)
  end

  test "waits if there are too many requests to a service" do
    url = FakeService.start([[stream(), {:repeat, "a"}], [stream(), {:send, "b"}]])
    one_at_a_time = [finch: [size: 1]]
    first = spawn_post(url, one_at_a_time)
    assert_receive {:piece, "a" <> _more}
    spawn_post(url, one_at_a_time)
    refute_receive {:request, 2, _request}, 50
    Process.exit(first, :kill)
    assert_receive {:result, {:ok, "b"}}
  end

  test "takes the options of Req" do
    for options <- [[connect_options: [timeout: 1_000]], [finch: [conn_max_idle_time: 1_000]]] do
      url = FakeService.start([[stream(), {:send, "ok"}]])
      assert post(url, [], options) == {:ok, "ok"}
    end

    assert_raise ArgumentError, ~r/unknown option :timeout/, fn -> HTTP.new(timeout: 1) end
  end

  describe "an error" do
    test "has the status and the body" do
      # Not tried again, although the service asks for it
      for {status, headers} <- [{401, ""}, {404, ""}, {503, "retry-after: 1\r\n"}] do
        url = FakeService.start([[respond(status, "no", headers)]])
        assert post(url) == {:error, {:http_status, status, "no"}, ""}
        assert_receive {:request, 1, _request}
      end

      cut_off = {:send, "HTTP/1.1 500 No\r\ncontent-length: 9\r\n\r\nno"}
      assert post(FakeService.start([[cut_off]])) == {:error, {:http_status, 500, "no"}, ""}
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
      assert post(url, [], receive_timeout: 50) == {:error, {:connection, :timeout}, ""}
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
               {:error, {:connection, :econnrefused}, ""}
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
      assert post(url, [], tls(cacerts: trusted)) == {:ok, "ok"}
    end

    @tag :capture_log
    test "refuses any other", %{url: url, trusted: trusted} do
      assert inspect(post(url)) =~ "unknown_ca"

      other = String.replace(url, "localhost", "127.0.0.1")
      assert inspect(post(other, [], tls(cacerts: trusted))) =~ "hostname_check_failed"
    end
  end

  defp post(url, headers \\ [], opts \\ [], fun \\ &{:cont, &2 <> &1}),
    do: HTTP.post(url, headers, "{}", opts, "", fun)

  # Tells the test about each piece and the result.
  defp spawn_post(url, options \\ []) do
    test = self()

    spawn(fn ->
      result =
        post(url, [], options, fn piece, acc ->
          send(test, {:piece, piece})
          {:cont, acc <> piece}
        end)

      send(test, {:result, result})
    end)
  end

  defp chunk(piece), do: [Integer.to_string(byte_size(piece), 16), "\r\n", piece, "\r\n"]

  defp tls(options), do: [finch: [conn_opts: [transport_opts: options]]]
end
