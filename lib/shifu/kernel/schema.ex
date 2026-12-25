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
  def string_keys(_root, args), do: string_keys(args)

  defp string_keys(map) when is_map(map) and not is_struct(map) do
    plain = Map.new(map, fn {key, value} -> {string_key(key), string_keys(value)} end)
    if map_size(plain) == map_size(map), do: plain, else: map
  end

  defp string_keys([first | rest]), do: [string_keys(first) | string_keys(rest)]
  defp string_keys(other), do: other

  defp string_key(key) when is_atom(key), do: Atom.to_string(key)
  defp string_key(key), do: key

  @doc """
  Checks the arguments of a call.

  They are JSON, with strings as keys. The tool gets them as they are, whatever
  the schema would make of them.
  """
  @spec check_input(t(), term()) :: :ok | {:error, [String.t()]}
  def check_input(:any, _args), do: :ok

  def check_input(root, args) do
    validate(root, args)
  rescue
    # It takes nothing but JSON, so for instance no atoms as keys.
    _error -> {:error, ["it is not JSON"]}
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

  # That something further inside is wrong is said there.
  defp messages(%{instanceLocation: at, errors: errors}) do
    for %{message: message, kind: kind} <- errors,
        kind not in [:properties, :additionalProperties, :items],
        do: "#{at}: #{message}"
  end
end
