defmodule Shifu.Plugins.Model.References do
  @moduledoc false
  # Puts values where references are, in the options of a provider and in the
  # parameters of a request. A provider only knows functions for what is secret.

  alias Shifu.Plugins.Secrets
  alias Shifu.Plugins.Secrets.Ref
  alias Shifu.Tool
  alias Shifu.Tool.Context

  # The same request would get these again.
  @no_use [
    :secret_not_found,
    :variable_not_found,
    :unknown_secret,
    :unknown_variable,
    :rejected,
    :held
  ]

  @doc "The tools that read the references in the options of a provider."
  @spec reads(keyword()) :: [String.t()]
  def reads(opts),
    do: Enum.uniq(for %Ref{kind: kind} <- found(opts), do: "read_#{kind}")

  @doc "The options without the references, to check the others before there are values."
  @spec without(keyword()) :: keyword()
  def without(opts) do
    if found(opts) == [], do: opts, else: Enum.reduce([:api_key, :headers], opts, &drop/2)
  end

  defp drop(:api_key, opts) do
    case opts[:api_key] do
      %Ref{} -> Keyword.replace!(opts, :api_key, fn -> nil end)
      _other -> opts
    end
  end

  defp drop(:headers, opts) do
    case opts[:headers] do
      headers when is_list(headers) ->
        Keyword.replace!(opts, :headers, Enum.reject(headers, &match?({_name, %Ref{}}, &1)))

      _other ->
        opts
    end
  end

  @doc "The options with the values as functions, or `:none` if there is no reference."
  @spec options(keyword(), Context.t()) :: {:ok, keyword()} | :none | {:error, term()}
  def options(opts, context) do
    if found(opts) == [] do
      :none
    else
      with {:ok, opts} <- api_key(opts, context), do: headers(opts, context)
    end
  end

  defp api_key(opts, context) do
    case opts[:api_key] do
      %Ref{} = ref ->
        case read(ref, context) do
          {:ok, key} -> {:ok, Keyword.replace!(opts, :api_key, fn -> key end)}
          :absent -> {:ok, Keyword.delete(opts, :api_key)}
          error -> error
        end

      _other ->
        {:ok, opts}
    end
  end

  # With a reference, all of them go as one function: a value may not be written here.
  defp headers(opts, context) do
    headers = opts[:headers]

    if is_list(headers) and Enum.any?(headers, &match?({_name, %Ref{}}, &1)) do
      with {:ok, headers} <- each(headers, &header(&1, context)),
           do: {:ok, Keyword.replace!(opts, :headers, fn -> headers end)}
    else
      {:ok, opts}
    end
  end

  defp header({name, %Ref{} = ref}, context) do
    with {:ok, value} <- read(ref, context), do: {:ok, {name, value}}
  end

  defp header(header, _context), do: {:ok, header}

  @doc "The parameters of a request with the values, whatever maps and lists they are in."
  @spec params(term(), Context.t()) :: {:ok, term()} | {:error, Tool.failure()}
  def params(params, context) do
    with :absent <- value(params, context), do: {:ok, nil}
  end

  defp value(%Ref{} = ref, context), do: read(ref, context)
  defp value(list, context) when is_list(list), do: each(list, &value(&1, context))

  defp value(map, context) when is_map(map) and not is_struct(map) do
    pair = fn {key, value} ->
      with {:ok, value} <- value(value, context), do: {:ok, {key, value}}
    end

    with {:ok, pairs} <- each(Map.to_list(map), pair), do: {:ok, Map.new(pairs)}
  end

  defp value(other, _context), do: {:ok, other}

  # What is absent is left out, and the first error ends it.
  defp each([], _fun), do: {:ok, []}

  defp each([head | tail], fun) do
    case fun.(head) do
      {:ok, head} -> with {:ok, tail} <- each(tail, fun), do: {:ok, [head | tail]}
      :absent -> each(tail, fun)
      error -> error
    end
  end

  defp read(ref, context) do
    case Secrets.fetch_or_absent(context, ref) do
      {:error, reason} -> {:error, failure(reason)}
      found -> found
    end
  end

  defp failure(:not_configured), do: {:no_retry, :not_configured}
  defp failure({why, _what} = reason) when why in @no_use, do: {:no_retry, reason}
  # Such as a source that can't be reached: that is tried again.
  defp failure(reason), do: reason

  # The references that count in options.
  defp found(opts) do
    if Keyword.keyword?(opts),
      do: for(%Ref{} = ref <- [opts[:api_key] | header_values(opts[:headers])], do: ref),
      else: []
  end

  defp header_values(headers) when is_list(headers), do: for({_name, value} <- headers, do: value)
  defp header_values(_headers), do: []
end
