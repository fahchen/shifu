defmodule Shifu.Kernel.Index do
  @moduledoc """
  What the `Shifu.Kernel.Agent` knows of the Tape: the last position, the IDs the
  application has sent, and the calls that may still stream output.

  It is small, so that the agent doesn't hold the Session. The
  `Shifu.Kernel.TapeWriter` computes it from the Tape.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.State
  alias Shifu.Session

  typed_structor do
    @typedoc """
      * `lines` - of the Tape, to number what is read for subscribers
      * `open` - calls without an outcome, unless they are over already
    """
    field :position, non_neg_integer(), enforce: true
    field :lines, Lines.t(), enforce: true
    field :ids, %{optional({Entry.type(), term()}) => Entry.position()}, enforce: true
    field :open, MapSet.t(Entry.call_id()), enforce: true
  end

  @doc "The index of a Tape that leads to this state."
  @spec of(State.t()) :: t()
  def of(%State{session: session, lines: lines}) do
    open = for {id, %{outcome: nil}} <- session.calls, into: MapSet.new(), do: id
    %__MODULE__{position: session.position, lines: lines, ids: session.ids, open: open}
  end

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

  defp entry(index, %Entry{position: position} = entry) do
    {entry, lines} = Lines.add(index.lines, entry)

    ids =
      case Session.id_key(entry) do
        nil -> index.ids
        key -> Map.put_new(index.ids, key, position)
      end

    calls(%{index | position: position, lines: lines, ids: ids}, entry)
  end

  defp calls(index, %Entry{type: :call_requested, number: id}),
    do: %{index | open: MapSet.put(index.open, id)}

  defp calls(index, %Entry{type: :call_finished, data: %{call_id: id}}), do: close(index, id)
  defp calls(index, %Entry{}), do: index
end
