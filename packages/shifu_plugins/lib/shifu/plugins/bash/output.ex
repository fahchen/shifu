defmodule Shifu.Plugins.Bash.Output do
  @moduledoc false

  # Where the output of a command goes: each piece to whoever follows, and the end is kept.

  use TypedStructor

  typed_structor do
    field :emit, (binary() -> :ok), enforce: true
    field :max, pos_integer(), enforce: true
    field :kept, binary(), default: ""
  end

  @doc "The end of the output, and that it is only the end if there was more."
  @spec to_text(t()) :: String.t()
  def to_text(%__MODULE__{kept: kept, max: max}) when byte_size(kept) <= max,
    do: String.replace_invalid(kept)

  def to_text(%__MODULE__{kept: kept, max: max}),
    do: "[only the last #{max} bytes]\n" <> String.replace_invalid(last(kept, max))

  @doc false
  @spec add(t(), binary()) :: t()
  def add(%__MODULE__{kept: kept, max: max} = output, piece) do
    :ok = output.emit.(piece)
    # One more than is shown, to know whether there was more.
    %{output | kept: last(kept <> piece, max + 1)}
  end

  # A copy, or the whole of it stays in memory.
  defp last(text, max) when byte_size(text) <= max, do: text
  defp last(text, max), do: text |> binary_part(byte_size(text), -max) |> :binary.copy()

  defimpl Collectable do
    alias Shifu.Plugins.Bash.Output

    @spec into(Output.t()) ::
            {Output.t(), (Output.t(), {:cont, binary()} | :done | :halt -> Output.t() | :ok)}
    def into(output) do
      {output,
       fn
         output, {:cont, piece} -> Output.add(output, piece)
         output, :done -> output
         _output, :halt -> :ok
       end}
    end
  end
end
