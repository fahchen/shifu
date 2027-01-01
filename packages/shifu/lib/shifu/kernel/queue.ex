defmodule Shifu.Kernel.Queue do
  @moduledoc """
  What was pushed to a line and isn't on the Tape yet, see `Shifu.push/3`.

  Everything waits until no Run is open. Then the next Run takes all of it, and writes one
  after the other. Whoever sent something hears once what became of it, and only then it is
  gone from here. If the Run is stopped before, the rest waits for the one after that.

  It is in memory only. If the line breaks, whoever sent something hears that.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Session

  typed_structor do
    @typedoc """
      * `waiting` - for the next Run, oldest first
      * `taken` - by the Run that is open or about to be
      * `kind` - what that Run is for
    """

    field :waiting, [item()], default: []
    field :taken, [item()], default: []
    field :kind, Entry.kind(), default: :call
  end

  @typedoc "What to write, and who waits for that."
  @type item :: {Entry.t(), [GenServer.from() | nil]}

  @doc "Adds something. If the same is there, whoever sent it again waits for that one."
  @spec add(t(), Entry.t(), GenServer.from() | nil) :: t()
  def add(%__MODULE__{waiting: waiting, taken: taken} = queue, %Entry{} = entry, from) do
    cond do
      has?(taken, entry) -> %{queue | taken: join(taken, entry, from)}
      has?(waiting, entry) -> %{queue | waiting: join(waiting, entry, from)}
      true -> %{queue | waiting: Enum.concat(waiting, [{entry, [from]}])}
    end
  end

  @doc """
  Has something that nobody has sent wait before all others, unless it is there. What was
  taken for a Run waits behind it again, so none may be open.
  """
  @spec first(t(), Entry.t()) :: t()
  def first(%__MODULE__{waiting: waiting, taken: taken} = queue, %Entry{} = entry) do
    if has?(taken, entry) or has?(waiting, entry),
      do: queue,
      else: %{queue | waiting: [{entry, []} | taken ++ waiting], taken: []}
  end

  @doc "Takes out what waits and `written?` says is on the Tape, and says who waits for each."
  @spec written(t(), (Entry.t() -> as_boolean(term()))) :: {[item()], t()}
  def written(%__MODULE__{} = queue, written?) do
    {there, waiting} = Enum.split_with(queue.waiting, fn {entry, _froms} -> written?.(entry) end)
    {there, %{queue | waiting: waiting}}
  end

  @doc "Whether the same is there."
  @spec has?(t() | [item()], Entry.t()) :: boolean()
  def has?(%__MODULE__{waiting: waiting, taken: taken}, entry),
    do: has?(waiting, entry) or has?(taken, entry)

  def has?(items, entry), do: Enum.any?(items, &same?(&1, entry))

  defp join(items, entry, from) do
    Enum.map(items, fn {first, froms} = item ->
      if same?(item, entry), do: {first, [from | froms]}, else: item
    end)
  end

  defp same?({one, _froms}, other), do: Session.id_key(one) == Session.id_key(other)

  @doc "How many there are."
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{waiting: waiting, taken: taken}), do: length(waiting) + length(taken)

  @doc "Has the next Run take all that waits. It asks the model if there is an input."
  @spec take(t()) :: t()
  def take(%__MODULE__{waiting: waiting, taken: []} = queue) do
    input? = Enum.any?(waiting, fn {entry, _froms} -> entry.type == :input_received end)
    %{queue | waiting: [], taken: waiting, kind: if(input?, do: :model, else: :call)}
  end

  def take(%__MODULE__{} = queue), do: queue

  @doc "What the Run is to write next, `nil` if it has written all it took."
  @spec next(t()) :: Entry.t() | nil
  def next(%__MODULE__{taken: []}), do: nil
  def next(%__MODULE__{taken: [{entry, _froms} | _later]}), do: entry

  @doc "Takes out what the Run was to write next, and says who waits to hear of it."
  @spec done(t(), Entry.t()) :: {[GenServer.from()], t()}
  def done(%__MODULE__{taken: [{entry, froms} | later]} = queue, %Entry{} = entry),
    do: {froms, %{queue | taken: later}}

  # The Run was stopped meanwhile, or whoever waited has got an answer.
  def done(%__MODULE__{} = queue, %Entry{}), do: {[], queue}

  @doc "The Run ends, and what it hasn't written waits for the next one."
  @spec give_back(t()) :: t()
  def give_back(%__MODULE__{waiting: waiting, taken: taken} = queue),
    do: %{queue | waiting: taken ++ waiting, taken: []}

  @doc "Takes out what is the same as that."
  @spec drop(t(), Entry.t()) :: t()
  def drop(%__MODULE__{waiting: waiting, taken: taken} = queue, entry) do
    others = &Enum.reject(&1, fn item -> same?(item, entry) end)
    %{queue | waiting: others.(waiting), taken: others.(taken)}
  end

  @doc "Takes out everything, and says who waits for each."
  @spec empty(t()) :: {[item()], t()}
  def empty(%__MODULE__{waiting: waiting, taken: taken}), do: {taken ++ waiting, %__MODULE__{}}
end
