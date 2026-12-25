defmodule Shifu.Model.HTTP do
  @moduledoc """
  Sends a request to a service and reads the answer while it comes in.

  It uses `:httpc` of Erlang, with a profile named `:shifu`. A proxy is set
  there:

      :inets.start(:httpc, profile: :shifu)
      :httpc.set_options([https_proxy: {{~c"proxy.local", 8080}, []}], :shifu)

  Every request has a connection of its own. Otherwise `:httpc` may put it behind
  an answer that is still coming in. The connection is closed as soon as the
  calling process is gone, even if it was killed, so that the service doesn't
  go on with an answer that nobody reads.

  Redirects are not followed, because the key would go along, and nothing is
  tried again: that is up to the loop.
  """

  @profile :shifu

  @typedoc """
    * `connect_timeout` - in milliseconds
    * `idle_timeout` - how long nothing may come in, in milliseconds
    * `ssl` - options for TLS. The certificate of the service is always checked
      unless they say otherwise.
  """
  @type opts :: %{connect_timeout: timeout(), idle_timeout: timeout(), ssl: keyword()}

  @type reason ::
          {:http_status, pos_integer(), body :: binary()}
          | {:connection, term()}
          | :idle_timeout

  @doc """
  Posts JSON and reduces the pieces of the answer.

  The function returns `{:halt, acc}` when it has seen enough. An error comes
  with what there was until then.
  """
  @spec post(String.t(), [{String.t(), String.t()}], iodata(), opts(), acc, fun) ::
          {:ok, acc} | {:error, reason(), acc}
        when acc: term(), fun: (binary(), acc -> {:cont, acc} | {:halt, acc})
  def post(url, headers, body, opts, acc, fun) do
    case Enum.find(headers, fn {_name, value} -> not header_value?(value) end) do
      nil -> post_checked(url, headers, body, opts, acc, fun)
      {name, _value} -> {:error, {:connection, {:invalid_header, name}}, acc}
    end
  end

  @doc """
  Whether something can be the value of a header: text of printable ASCII characters.

  `:httpc` refuses or sends other values, and its errors show them, also if they are
  secret.
  """
  @spec header_value?(term()) :: boolean()
  def header_value?(value), do: is_binary(value) and value =~ ~r/\A[\t -~]*\z/

  defp post_checked(url, headers, body, opts, acc, fun) do
    headers = for {name, value} <- [{"connection", "close"} | headers], do: header(name, value)
    request = {to_charlist(url), headers, ~c"application/json", IO.iodata_to_binary(body)}
    caller = self()
    guard = spawn(fn -> guard(caller, request, opts) end)

    receive do
      {^guard, {:ok, id}} ->
        result = read(id, opts.idle_timeout, acc, fun)
        send(guard, {:done, caller})
        result

      {^guard, {:error, reason}} ->
        {:error, {:connection, reason}, acc}
    end
  end

  defp header(name, value), do: {to_charlist(name), to_charlist(value)}

  # Makes the request on behalf of the caller, and cancels it once the caller is
  # done or gone. A request that is over doesn't mind.
  defp guard(caller, request, opts) do
    monitor = Process.monitor(caller)
    result = start(caller, request, opts)
    send(caller, {self(), result})

    with {:ok, id} <- result do
      receive do
        {:done, ^caller} -> :ok
        {:DOWN, ^monitor, :process, ^caller, _reason} -> :ok
      end

      :httpc.cancel_request(id, @profile)
    end
  end

  defp start(caller, request, opts) do
    # It is most likely running already.
    _started = :inets.start(:httpc, profile: @profile)

    http_opts =
      [
        timeout: :infinity,
        connect_timeout: opts.connect_timeout,
        autoredirect: false,
        autoretry: 0
      ] ++
        tls(opts.ssl)

    opts = [sync: false, stream: {:self, :once}, body_format: :binary, receiver: caller]
    :httpc.request(:post, request, http_opts, opts, @profile)
  catch
    # The reason holds the request, and so the key.
    :exit, _reason -> {:error, :client_not_running}
  end

  # Without options of our own :httpc checks the certificate.
  defp tls([]), do: []

  defp tls(ssl) do
    match = :public_key.pkix_verify_hostname_match_fun(:https)
    defaults = [verify: :verify_peer, customize_hostname_check: [match_fun: match]]
    [ssl: Keyword.merge(defaults, ssl)]
  end

  # The handler sends the next piece when it is asked to, so that a fast service
  # doesn't fill the mailbox.
  defp read(id, timeout, acc, fun, handler \\ nil) do
    receive do
      {:http, {^id, :stream_start, _headers, handler}} ->
        :ok = :httpc.stream_next(handler)
        read(id, timeout, acc, fun, handler)

      {:http, {^id, :stream, piece}} ->
        case fun.(piece, acc) do
          {:cont, acc} ->
            :ok = :httpc.stream_next(handler)
            read(id, timeout, acc, fun, handler)

          {:halt, acc} ->
            {:ok, acc}
        end

      {:http, {^id, :stream_end, _headers}} ->
        {:ok, acc}

      {:http, {^id, {:error, reason}}} ->
        {:error, {:connection, reason(reason)}, acc}

      {:http, {^id, {{_version, status, _phrase}, _headers, body}}} ->
        {:error, {:http_status, status, body}, acc}
    after
      timeout -> {:error, :idle_timeout, acc}
    end
  end

  # Through a proxy it also holds the TLS options, and maybe a private key.
  defp reason({:failed_connect, info}), do: {:failed_connect, info |> List.last() |> elem(2)}
  defp reason(reason), do: reason
end
