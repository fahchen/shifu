defmodule Shifu.Kernel.Options do
  @moduledoc false
  # Each list of options has a schema, see `NimbleOptions`. A value may be a secret, so no
  # error shows one, neither in its message nor in its fields.

  @doc "The schema of the options, in which each of them is redacted."
  @spec schema!(keyword(keyword())) :: NimbleOptions.t()
  def schema!(options),
    do: NimbleOptions.new!(for {name, spec} <- options, do: {name, [redact: true] ++ spec})

  @doc "The options with the defaults of those that aren't given."
  @spec validate!(keyword(), NimbleOptions.t()) :: keyword()
  def validate!(opts, schema) do
    case validate(opts, schema) do
      {:ok, opts} -> opts
      {:error, error} -> raise ArgumentError, Exception.message(error)
    end
  end

  @spec validate(keyword(), NimbleOptions.t()) ::
          {:ok, keyword()} | {:error, NimbleOptions.ValidationError.t()}
  def validate(opts, schema) do
    if not Keyword.keyword?(opts), do: raise(ArgumentError, "options have to be a keyword list")

    with {:error, %{key: keys} = error} when is_list(keys) <- NimbleOptions.validate(opts, schema),
         do: {:error, %{error | message: "unknown or repeated options #{inspect(keys)}"}}
  end

  # Types that `NimbleOptions` doesn't have. Its `:map` has atoms as keys.

  @spec map(term()) :: {:ok, map()} | {:error, String.t()}
  def map(%{} = map), do: {:ok, map}
  def map(_other), do: {:error, "expected a map"}

  @spec not_nil(term()) :: {:ok, term()} | {:error, String.t()}
  def not_nil(nil), do: {:error, "expected anything but nil"}
  def not_nil(value), do: {:ok, value}
end
