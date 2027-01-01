defmodule Shifu.Plugins.Model.HTTP do
  @moduledoc """
  Sends a request to a service with `Req`, and reads the answer while it comes in.

  The options are those of `Req.new/1`. Some have other defaults here, because a model
  may think for a while, and what to do about a failure is up to `Shifu.Plugins.Model`:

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
  `t:Shifu.Tool.failure/0`:

    * A status from 300 to 499 is `{:no_retry, {:http_status, status, body}}`. Not so
      408, 409, 425 and 429, which may be over soon. The header `x-should-retry`, which
      OpenAI and Anthropic send, counts for more than the status.
    * Another status is `{:http_status, status, body}`. If the service says when to come
      back, in the header `retry-after-ms` or `retry-after`, it is
      `{:retry_after, milliseconds, {:http_status, status, body}}`.
    * `{:connection, reason}` - it couldn't connect, or the connection broke. That is also
      all there is to know if it breaks after the status, but before any of the body.

  Of an error body only the first 8,000 bytes are kept. The rest is not read.
  """

  @defaults [
    receive_timeout: 600_000,
    retry: false,
    redirect: false
  ]

  @wait [pool_timeout: :infinity]

  @soon_over [408, 409, 425, 429]
  # Enough of an error body to say what went wrong, and no more.
  @max_error_body 8_000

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
      nil ->
        url |> request(headers, body, options, acc, fun) |> Req.Request.run_request() |> answer()

      {name, _value} ->
        {:error, {:no_retry, {:connection, {:invalid_header, name}}}, acc}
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

  defp request(url, headers, body, options, acc, fun) do
    options
    |> new()
    |> Req.merge(method: :post, url: url, headers: headers, body: body, raw: true)
    |> Req.merge(into: &read(&1, &2, fun))
    |> Req.Request.put_header("content-type", "application/json")
    # Both only matter if the options turn on the retries of `Req`: each try starts from
    # the beginning, and there is none once somebody has seen a piece.
    |> Req.Request.append_request_steps(shifu_start: &keep(&1, acc, :nothing))
    |> Req.Request.prepend_error_steps(shifu_broken: &give_up/1)
  end

  # What came in is kept in the request, because `Req` returns no response after an error:
  # what `fun` made of the pieces, and `:answer` or the response with another status.
  defp keep(request, acc, seen), do: Req.Request.put_private(request, :shifu_read, {acc, seen})
  defp kept(request), do: Req.Request.get_private(request, :shifu_read)

  defp read({:data, piece}, {request, %{status: 200} = response}, fun) do
    {acc, _seen} = kept(request)
    {next, acc} = fun.(piece, acc)
    {next, {keep(request, acc, :answer), response}}
  end

  defp read({:data, piece}, {request, response}, _fun) do
    {acc, _seen} = kept(request)
    body = [response.body | piece]
    response = %{response | body: clip(body)}
    next = if IO.iodata_length(body) > @max_error_body, do: :halt, else: :cont
    {next, {keep(request, acc, response), response}}
  end

  defp clip(body) do
    if IO.iodata_length(body) <= @max_error_body,
      do: body,
      else: body |> IO.iodata_to_binary() |> binary_part(0, @max_error_body)
  end

  defp give_up({request, error}) do
    case kept(request) do
      {_acc, :answer} -> Req.Request.halt(request, error)
      _no_piece -> {request, error}
    end
  end

  defp answer({request, result}) do
    case {result, kept(request)} do
      {%Req.Response{status: 200}, {acc, _seen}} -> {:ok, acc}
      {%Req.Response{} = response, {acc, _seen}} -> refused(response, acc)
      # The status says more than that the rest is missing.
      {_error, {acc, %Req.Response{} = response}} -> refused(response, acc)
      {error, {acc, _seen}} -> {:error, {:connection, reason(error)}, acc}
    end
  end

  defp refused(%{status: status, body: body} = response, acc),
    do: {:error, failure(response, {:http_status, status, IO.iodata_to_binary(body)}), acc}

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

  defp reason(error), do: Map.get(error, :reason, error.__struct__)
end
