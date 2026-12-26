defmodule Shifu.Model.Request do
  @moduledoc false

  alias Shifu.Model.Conversation
  alias Shifu.Model.HTTP
  alias Shifu.Model.SSE

  @defaults [base_url: nil, api_key: nil, headers: [], req_options: []]
  @max_error 2_000
  @min_secret 8

  @spec init(keyword(), module(), keyword()) :: map()
  def init(opts, module, extra_defaults \\ []) do
    defaults = Keyword.merge(@defaults, extra_defaults)
    unknown = Keyword.keys(opts) -- Keyword.keys(defaults)
    opts = defaults |> Keyword.merge(opts) |> Map.new()

    cond do
      unknown != [] ->
        raise ArgumentError, "unknown options for #{inspect(module)}: #{inspect(unknown)}"

      not (is_binary(opts.base_url) and opts.base_url =~ ~r{\Ahttps?://}) ->
        raise ArgumentError, "#{inspect(module)} needs a :base_url with http:// or https://"

      opts.api_key != nil and not is_function(opts.api_key, 0) ->
        raise ArgumentError, ":api_key has to be a function that returns the key"

      true ->
        _request = HTTP.new(opts.req_options)
        opts
    end
  end

  @spec headers(map(), (String.t() -> {String.t(), String.t()})) ::
          {:ok, [{String.t(), String.t()}], [String.t()]} | {:error, :invalid_api_key}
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

  @spec reason(term(), [String.t()]) :: term()
  def reason({:http_status, status, body}, secrets),
    do: {:http_status, status, error(body, secrets)}

  def reason(reason, _secrets), do: reason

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
    |> Enum.reduce(text, &String.replace(&2, &1, "[secret]"))
    |> String.slice(0, @max_error)
  end

  def hide(other, _secrets), do: other

  defp key(key) when is_binary(key) do
    key = String.trim(key)
    if key != "" and HTTP.header_value?(key), do: {:ok, key}, else: {:error, :invalid_api_key}
  end

  defp key(_no_text), do: {:error, :invalid_api_key}

  defp secret(option, function) do
    function.()
  rescue
    error ->
      message = "the function for #{option} broke with #{inspect(error.__struct__)}"
      reraise RuntimeError, [message: message], __STACKTRACE__
  end
end
