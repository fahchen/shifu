defmodule Shifu.Kernel.Index do
  @moduledoc """
  What the `Shifu.Kernel.Agent` knows of the Tape: its lines, and the calls that may
  still stream output.

  It is small, so that the agent doesn't hold the Session. The
  `Shifu.Kernel.TapeWriter` computes it from the Tape.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.State

  typed_structor do
    @typedoc """
      * `lines` - of the Tape
      * `open` - calls without an outcome, unless they are over already
    """
    field :lines, Lines.t(), enforce: true
    field :open, MapSet.t(Entry.call_id()), enforce: true
  end

  @doc "The index of a Tape that leads to this state."
  @spec of(State.t()) :: t()
  def of(%State{lines: lines}), do: %__MODULE__{lines: lines, open: lines.open}

  @doc "The index once these entries are written too."
  @spec add(t(), [Entry.t()]) :: t()
  def add(%__MODULE__{} = index, entries), do: Enum.reduce(entries, index, &entry(&2, &1))

  @doc "Takes note that a call is over, though its outcome may not be written yet."
  @spec close(t(), Entry.call_id()) :: t()
  def close(%__MODULE__{} = index, call_id),
    do: %{index | open: MapSet.delete(index.open, call_id)}

  @doc "Whether output of the call is still to be shown."
  @spec open?(t(), Entry.call_id()) :: boolean()
  def open?(%__MODULE__{open: open}, call_id), do: MapSet.member?(open, call_id)

  defp entry(index, entry), do: calls(%{index | lines: Lines.add(index.lines, entry)}, entry)

  defp calls(index, %Entry{type: :call_requested} = entry),
    do: %{index | open: MapSet.put(index.open, Entry.position(entry))}

  # It may have been the call of a fork, whose calls and those below go with it.
  defp calls(index, %Entry{
         type: :call_finished,
         line: line,
         data: %{call_id: {line, _number} = id}
       }) do
    index = close(index, id)
    %{index | open: MapSet.reject(index.open, &Lines.finished?(index.lines, &1))}
  end

  defp calls(index, %Entry{}), do: index
end
