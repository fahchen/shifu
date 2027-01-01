defmodule Shifu.Plugins.Options do
  @moduledoc false
  # Checks a keyword list as `Keyword.validate!/2` and `Keyword.fetch!/2` do. Their messages
  # show the whole list, and these only name the option.

  @doc "The options with the defaults in `allowed`, if there are no others and none twice."
  @spec validate!(keyword(), [atom() | {atom(), term()}]) :: keyword()
  def validate!(opts, allowed) do
    if not Keyword.keyword?(opts), do: raise(ArgumentError, "options have to be a keyword list")

    case Keyword.validate(opts, allowed) do
      {:ok, opts} -> opts
      {:error, keys} -> raise ArgumentError, "unknown or repeated options #{inspect(keys)}"
    end
  end

  @doc "The value of an option that has to be there."
  @spec fetch!(keyword(), atom()) :: term()
  def fetch!(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "the option #{inspect(key)} is missing"
    end
  end
end
