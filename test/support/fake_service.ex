defmodule Shifu.FakeService do
  @moduledoc """
  A web server that does what a test says, one script for each connection.

  A script is a list of steps, or a function that makes them from the request.

  The test gets `{:request, number, request}` for each request, with the names of
  the headers in lower case, and `{:closed, number}` when the client has closed
  the connection.

  ## Steps

    * `{:send, data}` - sends something
    * `{:repeat, data}` - sends it again and again, until the client closes the
      connection or `stop/1` is called with the process in
      `{:repeating, number, pid}`. `:httpc` holds back what comes with the headers
      until there is more, so this is how to make sure that something arrives.
    * `:until_closed` - waits until the client closes the connection
  """

  @type script :: [step()] | (map() -> [step()])
  @type step :: {:send, iodata()} | {:repeat, iodata()} | :until_closed

  @doc """
  Starts a server and returns its URL.

  Connections beyond the last script get the last script. With `:tls` it speaks
  TLS with these options.
  """
  @spec start([script()], keyword()) :: String.t()
  def start(scripts, opts \\ []) do
    test = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    tls = opts[:tls]
    spawn_link(fn -> accept(listener, scripts, 1, %{test: test, tls: tls}) end)
    "#{if tls, do: "https", else: "http"}://localhost:#{port}"
  end

  @doc "Ends a `:repeat` step."
  @spec stop(pid()) :: :ok
  def stop(service) do
    send(service, :stop)
    :ok
  end

  @doc "The start of an answer that ends when the connection does."
  @spec stream() :: step()
  def stream, do: {:send, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n"}

  @doc "Events, as services stream them."
  @spec events([map() | String.t()]) :: step()
  def events(events), do: {:send, Enum.map(events, &["data: ", event(&1), "\n\n"])}

  defp event(event) when is_binary(event), do: event
  defp event(event), do: JSON.encode!(event)

  @doc "A whole answer."
  @spec respond(pos_integer(), String.t(), String.t()) :: step()
  def respond(status, body, headers \\ "") do
    {:send,
     "HTTP/1.1 #{status} Some\r\ncontent-length: #{byte_size(body)}\r\n#{headers}\r\n#{body}"}
  end

  defp accept(listener, scripts, number, state) do
    {:ok, socket} = :gen_tcp.accept(listener)
    [script | more] = scripts

    {:ok, pid} =
      Task.start(fn ->
        receive do
          :go -> serve(socket, script, number, state)
        end
      end)

    :ok = :gen_tcp.controlling_process(socket, pid)
    send(pid, :go)
    accept(listener, if(more == [], do: scripts, else: more), number + 1, state)
  end

  defp serve(socket, script, number, %{test: test, tls: nil}) do
    talk({:gen_tcp, socket}, script, number, test)
  end

  defp serve(socket, script, number, %{test: test, tls: tls}) do
    with {:ok, socket} <- :ssl.handshake(socket, tls),
         do: talk({:ssl, socket}, script, number, test)
  end

  defp talk({transport, socket}, script, number, test) do
    request = read({transport, socket}, "")
    send(test, {:request, number, request})

    steps = if is_function(script), do: script.(request), else: script

    Enum.each(steps, fn
      {:send, data} ->
        transport.send(socket, data)

      {:repeat, data} ->
        send(test, {:repeating, number, self()})
        repeat({transport, socket}, data, number, test)

      :until_closed ->
        {:error, _reason} = transport.recv(socket, 0)
        send(test, {:closed, number})
    end)

    transport.close(socket)
  end

  defp repeat({transport, socket}, data, number, test) do
    transport.send(socket, data)

    receive do
      :stop -> :ok
    after
      5 ->
        case transport.recv(socket, 0, 0) do
          {:error, :timeout} -> repeat({transport, socket}, data, number, test)
          {:error, _closed} -> send(test, {:closed, number})
        end
    end
  end

  defp read({transport, socket}, data) do
    with [head, body] <- String.split(data, "\r\n\r\n", parts: 2),
         request = request(head),
         true <- byte_size(body) == String.to_integer(request.headers["content-length"]) do
      Map.put(request, :body, body)
    else
      _incomplete ->
        {:ok, more} = transport.recv(socket, 0)
        read({transport, socket}, data <> more)
    end
  end

  defp request(head) do
    [first | headers] = String.split(head, "\r\n")
    [method, path, _version] = String.split(first, " ")

    headers =
      Map.new(headers, fn header ->
        [name, value] = String.split(header, ": ", parts: 2)
        {String.downcase(name), value}
      end)

    %{method: method, path: path, headers: headers}
  end
end
