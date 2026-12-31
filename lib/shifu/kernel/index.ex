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
      * `open` - calls without an outcome, and which try of each is the last one that is
        known of, 0 for none, or `:over` if only the outcome is still to be written
    """
    field :lines, Lines.t(), enforce: true
    field :open, %{optional(Entry.call_id()) => non_neg_integer() | :over}, enforce: true
  end

  @doc "The index of a Tape that leads to this state."
  @spec of(State.t()) :: t()
  def of(%State{lines: lines}), do: %__MODULE__{lines: lines, open: Map.new(lines.open, &{&1, 0})}

  @doc "The index once these entries are written too."
  @spec add(t(), [Entry.t()]) :: t()
  def add(%__MODULE__{} = index, entries), do: Enum.reduce(entries, index, &entry(&2, &1))

  @doc "Takes note that a call is over, though its outcome may not be written yet."
  @spec close(t(), Entry.call_id()) :: t()
  def close(%__MODULE__{} = index, call_id),
    do: %{index | open: Map.replace(index.open, call_id, :over)}

  @doc """
  Takes note that a line has another process. What ran for it before has ended, so a call
  that is sent again begins with the first try, also one that was over.
  """
  @spec again(t(), Entry.line()) :: t()
  def again(%__MODULE__{open: open} = index, line) do
    again = for {{^line, _number} = id, _try} <- open, into: open, do: {id, 0}
    %{index | open: again}
  end

  @doc "Takes note that a call is tried once more."
  @spec retrying(t(), Entry.call_id(), pos_integer()) :: t()
  def retrying(%__MODULE__{} = index, call_id, try),
    do: %{index | open: Map.replace_lazy(index.open, call_id, &last(&1, try))}

  defp last(:over, _late), do: :over
  defp last(_before, next), do: next

  @doc "Whether output of that try of a call is still to be shown."
  @spec shown?(t(), Entry.call_id(), pos_integer()) :: boolean()
  def shown?(%__MODULE__{open: open}, call_id, try) do
    case open do
      %{^call_id => last} when last != :over -> try >= last
      _over_or_ended -> false
    end
  end

  defp entry(index, entry), do: calls(%{index | lines: Lines.add(index.lines, entry)}, entry)

  defp calls(index, %Entry{type: :call_requested} = entry),
    do: %{index | open: Map.put(index.open, Entry.position(entry), 0)}

  # It may have been the call of a fork, whose calls and those below go with it.
  defp calls(index, %Entry{
         type: :call_finished,
         line: line,
         data: %{call_id: {line, _number} = id}
       }) do
    over? = fn {open, _try} -> open == id or Lines.finished?(index.lines, open) end
    %{index | open: Map.reject(index.open, over?)}
  end

  defp calls(index, %Entry{}), do: index
end
