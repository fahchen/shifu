defmodule Shifu.Model.HTTP do
  @moduledoc """
  Sends a request to a service with `Req`, and reads the answer while it comes in.

  The options are those of `Req.new/1`. Some have other defaults here, because a model
  may think for a while, and what to do about a failure is up to the loop:

    * `receive_timeout: 600_000` - how long nothing may come in, in milliseconds
    * `retry: false` - a request that is sent again would repeat its pieces
    * `redirect: false` - a redirect is an error
    * `finch: [pool_timeout: :infinity]` - a request waits for a free connection. Every
      running request needs one, and there are 50 for each service. For more, use
      `finch: [size: 200]`. With `:connect_options`, which `Req` doesn't allow beside
      this one, a request fails after 5 seconds without a connection.

  The connection is closed as soon as the calling process is gone, even if it was
  killed, so that the service doesn't go on with an answer that nobody reads.

  ## Errors

  An error says what it means for the same request, as a
  `t:Shifu.DefaultLoop.failure/0`:

    * A status from 300 to 499 is `{:no_retry, {:http_status, status, body}}`. Not so
      408, 409, 425 and 429, which may be over soon. The header `x-should-retry`, which
      OpenAI and Anthropic send, counts for more than the status.
    * Another status is `{:http_status, status, body}`. If the service says when to come
      back, in the header `retry-after-ms` or `retry-after`, it is
      `{:retry_after, milliseconds, {:http_status, status, body}}`.
    * `{:connection, reason}` - it couldn't connect, or the connection broke
  """

  @defaults [
    receive_timeout: 600_000,
    retry: false,
    redirect: false
  ]

  @wait [pool_timeout: :infinity]

  @soon_over [408, 409, 425, 429]

  @type error :: {:http_status, pos_integer(), body :: binary()} | {:connection, term()}
  @type reason ::
          error() | {:no_retry, error()} | {:retry_after, pos_integer(), error()}

  @doc """
  Posts JSON and reduces the pieces of the answer.

  The function returns `{:halt, acc}` when it has seen enough. An error comes
  with what there was until then.
  """
  @spec post(String.t(), [{String.t(), String.t()}], iodata(), keyword(), acc, fun) ::
          {:ok, acc} | {:error, reason(), acc}
        when acc: term(), fun: (binary(), acc -> {:cont, acc} | {:halt, acc})
  def post(url, headers, body, options, acc, fun) do
    case Enum.find(headers, fn {_name, value} -> not header_value?(value) end) do
      nil -> url |> request(headers, body, options) |> Req.post() |> answer(acc, fun)
      {name, _value} -> {:error, {:no_retry, {:connection, {:invalid_header, name}}}, acc}
    end
  end

  @doc """
  Whether something can be the value of a header: text of printable ASCII characters.

  The error for another one would show it, also if it is secret.
  """
  @spec header_value?(term()) :: boolean()
  def header_value?(value), do: is_binary(value) and value =~ ~r/\A[\t -~]*\z/

  @doc "Whether a request that got this status would get it again."
  @spec refused?(integer()) :: boolean()
  def refused?(status), do: status in 300..499 and status not in @soon_over

  @doc "Checks options. It raises if there is one that `Req` doesn't know."
  @spec new([option]) :: Req.Request.t() when option: {atom(), term()}
  def new(options) do
    options = Keyword.merge(@defaults, options)

    if options[:connect_options],
      do: Req.new(options),
      else: Req.new(Keyword.update(options, :finch, @wait, &Keyword.merge(@wait, &1)))
  end

  defp request(url, headers, body, options) do
    options
    |> new()
    |> Req.merge(url: url, headers: headers, body: body, into: :self, raw: true)
    |> Req.Request.put_header("content-type", "application/json")
  end

  defp answer({:ok, %{status: 200} = response}, acc, fun), do: read(response, acc, fun)

  defp answer({:ok, %{status: status} = response}, acc, _fun) do
    body =
      case read(response, [], &{:cont, [&2 | &1]}) do
        {:ok, body} -> body
        # The status says more than that the rest is missing.
        {:error, _reason, body} -> body
      end

    {:error, failure(response, {:http_status, status, IO.iodata_to_binary(body)}), acc}
  end

  defp answer({:error, error}, acc, _fun), do: {:error, {:connection, reason(error)}, acc}

  defp failure(response, error) do
    wait = retry_after_ms(response) || retry_after(response) || 0

    cond do
      no_use?(response) -> {:no_retry, error}
      wait > 0 -> {:retry_after, wait, error}
      true -> error
    end
  end

  defp no_use?(response) do
    case Req.Response.get_header(response, "x-should-retry") do
      ["true"] -> false
      ["false"] -> true
      _not_said -> refused?(response.status)
    end
  end

  defp retry_after_ms(response) do
    with [value] <- Req.Response.get_header(response, "retry-after-ms"),
         {ms, _fraction} <- Integer.parse(value) do
      ms
    else
      _not_said -> nil
    end
  end

  # `Req` raises for a header that is wrong or there twice.
  defp retry_after(response) do
    Req.Response.get_retry_after(response)
  rescue
    _error -> nil
  end

  # Not with `Enum.reduce_while/3`, which would lose what there was before an error.
  defp read(%{body: %{ref: ref}} = response, acc, fun) do
    receive do
      {^ref, _part} = message ->
        case Req.parse_message(response, message) do
          {:ok, [:done]} -> {:ok, acc}
          {:ok, [data: piece]} -> next(response, fun.(piece, acc), fun)
          {:ok, _trailers} -> read(response, acc, fun)
          {:error, error} -> {:error, {:connection, reason(error)}, acc}
        end
    end
  end

  defp next(response, {:cont, acc}, fun), do: read(response, acc, fun)

  defp next(response, {:halt, acc}, _fun) do
    :ok = Req.cancel_async_response(response)
    {:ok, acc}
  end

  defp reason(error), do: Map.get(error, :reason, error.__struct__)
end
