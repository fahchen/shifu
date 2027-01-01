defmodule Shifu.Kernel.Schema do
  @moduledoc """
  Checks values against the JSON Schemas of a tool.
  """

  @typedoc "A schema that is ready to check values. `:any` allows everything."
  @type t :: JSV.Root.t() | :any

  @doc """
  Gets a schema ready, or says what is wrong with it.

  An empty one allows anything, also what is not JSON.
  """
  @spec build(term()) :: {:ok, t()} | {:error, term()}
  def build(schema) when schema == %{}, do: {:ok, :any}

  # As JSON, the way a model gets it. What that can't express is a mistake here
  # and not in some request.
  def build(schema) when is_map(schema),
    do: with({:ok, json} <- to_json(schema), do: JSV.build(json))

  def build(_schema), do: {:error, :not_a_map}

  @doc """
  Gives arguments the keys they have as JSON: strings in place of atoms.

  Everything else stays, for `check_input/2` to look at. So does a map that would
  lose a key, and all that a tool without a schema gets.
  """
  @spec string_keys(t(), term()) :: term()
  def string_keys(:any, args), do: args
  def string_keys(_root, args), do: args |> normalize(true) |> elem(0)

  @doc """
  Checks the arguments of a call.

  They are JSON, with strings as keys. The tool gets them as they are, whatever
  the schema would make of them.
  """
  @spec check_input(t(), term()) :: :ok | {:error, [String.t()]}
  def check_input(:any, _args), do: :ok

  def check_input(root, args) do
    case normalize(args, false) do
      {_args, false} -> {:error, ["it is not JSON"]}
      {json, true} -> validate(root, json)
    end
  end

  @doc """
  Checks what a tool returned.

  It has to fit in the form a model would see: atoms count as strings, also as
  keys.
  """
  @spec check_output(t(), term()) :: :ok | {:error, [String.t()]}
  def check_output(:any, _value), do: :ok

  def check_output(root, value) do
    case to_json(value) do
      {:ok, json} -> validate(root, json)
      {:error, _reason} -> {:error, ["it is not JSON"]}
    end
  end

  defp to_json(value) do
    {:ok, value |> JSON.encode!() |> JSON.decode!()}
  rescue
    error -> {:error, error}
  end

  defp validate(root, value) do
    case JSV.validate(value, root, cast: false) do
      {:ok, _valid} -> :ok
      {:error, error} -> {:error, Enum.flat_map(JSV.normalize_error(error).details, &messages/1)}
    end
  end

  defp normalize(map, normalize_keys?) when is_map(map) and not is_struct(map) do
    {pairs, valid?} =
      Enum.map_reduce(map, true, fn {key, value}, valid? ->
        json_key = if normalize_keys?, do: normalize_key(key), else: key
        {json_value, value_valid?} = normalize(value, normalize_keys?)

        {{json_key, json_value},
         valid? and is_binary(json_key) and String.valid?(json_key) and value_valid?}
      end)

    normalized = Map.new(pairs)
    if map_size(normalized) < map_size(map), do: {map, false}, else: {normalized, valid?}
  end

  defp normalize(map, _normalize_keys?) when is_map(map), do: {map, false}

  defp normalize(list, normalize_keys?) when is_list(list),
    do: normalize_list(list, normalize_keys?)

  defp normalize(value, _normalize_keys?) when is_binary(value),
    do: {value, String.valid?(value)}

  defp normalize(value, _normalize_keys?) when is_number(value),
    do: {value, true}

  defp normalize(value, _normalize_keys?) when value in [nil, true, false], do: {value, true}
  defp normalize(value, _normalize_keys?), do: {value, false}

  defp normalize_list([], _normalize_keys?), do: {[], true}

  defp normalize_list([value | rest], normalize_keys?) do
    {json_value, value_valid?} = normalize(value, normalize_keys?)
    {json_rest, rest_valid?} = normalize_list(rest, normalize_keys?)
    {[json_value | json_rest], value_valid? and rest_valid?}
  end

  defp normalize_list(improper_tail, _normalize_keys?), do: {improper_tail, false}

  defp normalize_key(key) when is_atom(key), do: Atom.to_string(key)
  defp normalize_key(key), do: key

  # That something further inside is wrong is said there.
  defp messages(%{instanceLocation: at, errors: errors}) do
    for %{message: message, kind: kind} <- errors,
        kind not in [:properties, :additionalProperties, :items],
        do: "#{at}: #{message}"
  end
end
