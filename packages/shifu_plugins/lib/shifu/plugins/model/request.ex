defmodule Shifu.Plugins.Model.Request do
  @moduledoc false

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model.Conversation
  alias Shifu.Plugins.Model.HTTP
  alias Shifu.Plugins.Model.Native
  alias Shifu.Plugins.Model.SSE
  alias Shifu.Tool

  @schema [
    base_url: [required: true, type: {:custom, __MODULE__, :base_url, []}, redact: true],
    api_key: [type: {:or, [nil, {:fun, 0}]}, default: nil, redact: true],
    headers: [type: {:custom, __MODULE__, :headers, []}, default: [], redact: true],
    req_options: [type: :any, default: [], redact: true]
  ]
  @max_error 2_000
  # Headers that are for a key, whatever its value.
  @auth ~w(authorization x-api-key api-key x-goog-api-key proxy-authorization cookie)
  @min_secret 8

  # What a service calls an error that the same request would get again. There is no
  # status for it once the answer has begun.
  @out_of_money [
    "insufficient_quota",
    "credit_balance_exhausted",
    "organization_spend_limit_exceeded",
    "organization_usage_limit_exceeded",
    "project_spend_limit_exceeded",
    "api_key_spend_limit_exceeded",
    "billing_error",
    # The monthly cap of a tier at Anthropic. Its type is that of a rate limit.
    "enforced_spend_limit_reached"
  ]
  @refused [
    "invalid_request_error",
    "authentication_error",
    "permission_error",
    "not_found_error",
    "request_too_large",
    "invalid_prompt",
    "context_length_exceeded"
  ]

  @spec init(keyword(), module(), keyword()) :: map()
  def init(opts, module, extra \\ []) do
    schema = NimbleOptions.new!(@schema ++ extra)

    opts =
      case NimbleOptions.validate(opts, schema) do
        {:ok, opts} -> Map.new(opts)
        {:error, error} -> raise ArgumentError, "#{inspect(module)}: #{Exception.message(error)}"
      end

    case written_auth(opts.headers) do
      nil ->
        :ok

      header ->
        raise ArgumentError,
              "the header #{inspect(header)} may not be written in :headers: use " <>
                "Shifu.Plugins.Secrets.secret/1 with Shifu.Plugins.Model, or a function for all headers"
    end

    _request = HTTP.new(opts.req_options)
    opts
  end

  @doc false
  @spec base_url(term()) :: {:ok, String.t()} | {:error, String.t()}
  def base_url(url) when is_binary(url) do
    if url =~ ~r{\Ahttps?://},
      do: {:ok, url},
      else: {:error, "expected a URL with http:// or https://"}
  end

  def base_url(_url), do: {:error, "expected a URL with http:// or https://"}

  @doc false
  @spec headers(term()) :: {:ok, list() | (-> term())} | {:error, String.t()}
  def headers(headers) when is_function(headers, 0) or is_list(headers), do: {:ok, headers}
  def headers(_headers), do: {:error, "expected a list or a function that returns the headers"}

  # The name of one, and never its value: the message goes to the log.
  defp written_auth(headers) when is_function(headers), do: nil

  defp written_auth(headers) do
    names = for {name, _value} <- headers, do: name
    Enum.find(names, &(String.downcase(to_string(&1)) in @auth))
  end

  @spec headers(map(), (String.t() -> {String.t(), String.t()})) ::
          {:ok, [{String.t(), String.t()}], [String.t()]}
          | {:error, {:no_retry, :invalid_api_key}}
  def headers(%{api_key: api_key, headers: headers}, auth_fn) do
    {more, secrets} =
      if is_function(headers, 0) do
        more = secret(":headers", headers)
        {more, for({_name, value} <- more, do: value)}
      else
        {headers, []}
      end

    if api_key == nil do
      {:ok, more, secrets}
    else
      with {:ok, key} <- key(secret(":api_key", api_key)),
           do: {:ok, [auth_fn.(key) | more], [key | secrets]}
    end
  end

  @doc "Notes in the answer which service it is from, see `Shifu.Plugins.Model.Native`."
  @spec from({:ok, DefaultLoop.answer()} | error, String.t()) ::
          {:ok, DefaultLoop.answer()} | error
        when error: {:error, term()}
  def from({:ok, answer}, url), do: {:ok, Native.from(answer, url)}
  def from(error, _url), do: error

  @doc "Puts a value into the body, unless there is none."
  @spec maybe_put(map(), String.t(), term()) :: map()
  def maybe_put(map, _key, nil), do: map
  def maybe_put(map, key, value), do: Map.put(map, key, value)

  @spec read_sse(binary(), map(), (String.t(), map() -> {:cont | :halt, map()})) ::
          {:cont | :halt, map()}
  def read_sse(piece, state, read_event) do
    {events, rest} = SSE.parse(state.events, piece)

    Enum.reduce_while(events, {:cont, %{state | events: rest}}, fn event, {:cont, state} ->
      case read_event.(event, state) do
        {:cont, next} -> {:cont, {:cont, next}}
        {:halt, next} -> {:halt, {:halt, next}}
      end
    end)
  end

  @doc "The error of `Shifu.Plugins.Model.HTTP` without secrets, with what the service says in it."
  @spec reason(HTTP.reason(), [String.t()]) :: Tool.failure()
  def reason({:no_retry, reason}, secrets), do: no_retry(reason(reason, secrets))

  def reason({:retry_after, ms, reason}, secrets) do
    with {:http_status, _status, _error} = reason <- reason(reason, secrets),
         do: {:retry_after, ms, reason}
  end

  # It looks like a rate limit, but no wait brings the money back.
  def reason({:http_status, 429 = status, body}, secrets) do
    error = error(body, secrets)
    reason = {:http_status, status, error}
    if says?(error, @out_of_money), do: no_retry(reason), else: reason
  end

  def reason({:http_status, status, body}, secrets),
    do: {:http_status, status, error(body, secrets)}

  def reason({:connection, _reason} = reason, _secrets), do: reason

  @doc "An error that the service sent in the middle of an answer, without secrets."
  @spec service(term(), [String.t()]) :: Tool.failure()
  def service(error, secrets) do
    reason = {:service, hide(error, secrets)}

    if says?(error, @out_of_money) or says?(error, @refused) or refused_status?(error),
      do: no_retry(reason),
      else: reason
  end

  defp no_retry(reason), do: {:no_retry, reason}

  defp says?(%{} = error, names),
    do: Enum.any?([error["type"], error["code"], detail(error["details"])], &(&1 in names))

  defp says?(_text, _names), do: false

  defp detail(%{"error_code" => code}), do: code
  defp detail(_none), do: nil

  # Some services, such as vLLM, repeat the status.
  defp refused_status?(%{"code" => status}) when is_integer(status), do: HTTP.refused?(status)
  defp refused_status?(_error), do: false

  @spec error(binary(), [String.t()]) :: term()
  def error(body, secrets) do
    case JSON.decode(body) do
      {:ok, %{"error" => error}} -> hide(error, secrets)
      _other -> hide(Conversation.text(body), secrets)
    end
  end

  @spec hide(term(), [String.t()]) :: term()
  def hide(%{} = error, secrets),
    do: Map.new(error, fn {key, value} -> {key, hide(value, secrets)} end)

  def hide(list, secrets) when is_list(list), do: Enum.map(list, &hide(&1, secrets))

  def hide(text, secrets) when is_binary(text) do
    secrets
    |> Enum.filter(&(is_binary(&1) and byte_size(&1) >= @min_secret))
    |> Enum.flat_map(&forms/1)
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
    |> Enum.reduce(text, &String.replace(&2, &1, "[secret]"))
    |> String.slice(0, @max_error)
  end

  def hide(other, _secrets), do: other

  # A value, and how it looks once it is printed, encoded as JSON or put into a URL.
  defp forms(value) do
    printed =
      case inspect(value, limit: :infinity, printable_limit: :infinity) do
        <<?", quoted::binary>> -> binary_part(quoted, 0, byte_size(quoted) - 1)
        bytes -> bytes
      end

    json =
      if String.valid?(value),
        do: [value |> JSON.encode!() |> String.slice(1..-2//1)],
        else: []

    Enum.uniq([value, printed, URI.encode(value), URI.encode_www_form(value) | json])
  end

  defp key(key) when is_binary(key) do
    key = String.trim(key)
    if key != "" and HTTP.header_value?(key), do: {:ok, key}, else: invalid_key()
  end

  defp key(_no_text), do: invalid_key()
  defp invalid_key, do: {:error, no_retry(:invalid_api_key)}

  defp secret(option, function) do
    function.()
  rescue
    error ->
      message = "the function for #{option} broke with #{inspect(error.__struct__)}"
      reraise RuntimeError, [message: message], __STACKTRACE__
  end
end
