defmodule Shifu.Kernel.News do
  @moduledoc """
  How far a line has heard of all lines, and who follows the Session.

  A line tells its neighbours in the tree what it has written, and each passes on what is new
  to it. So every line hears of each entry once, and of those of one line in their order.
  With the entries comes the last number of their line. If something is missing, such as what
  a line wrote right before it broke, a task reads it from the Tape, and what arrives
  meanwhile waits for that.

  The followers are at the main line. One that lacks something gets that from the Tape first.
  The main line hears from every other one that the storage fails, too, so it knows how long
  that goes on.

  This is only data. What comes of it for the line itself and its neighbours, the
  `Shifu.Kernel.Runtime` does.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Storage
  alias Shifu.Kernel.Subscribers
  alias Shifu.Tape

  @main Lines.main()

  # In milliseconds. The storage has worked again if nothing failed for so long, not
  # counting how long one request may take.
  @quiet 15_000
  # Then a Session whose storage doesn't work is given up.
  @given_up_after 60_000
  # After a read that didn't work.
  @read_again 100

  @typedoc "Of the lines with something new, the last number."
  @type last :: %{optional(Entry.line()) => non_neg_integer()}

  @typep job ::
           {:heard, last(), [Entry.t()]}
           | {:subscribe, pid(), Subscribers.seen(), :start | :now, GenServer.from()}

  typed_structor do
    @typedoc """
      * `last` - the last number of each line that this has heard of, `nil` until the line
        has read the Tape
      * `jobs` - what waits for that, or until something is read
      * `reading` - the task that reads what is missing, or `:pause` after that has failed
      * `askers` - who waits until every follower is up to date
      * `down` - since when the storage doesn't work, and when it failed last, in
        monotonic milliseconds
    """

    field :tape, Tape.t(), enforce: true
    field :subscribers, Subscribers.t(), enforce: true
    field :last, last()
    field :jobs, :queue.queue(job()), enforce: true
    field :reading, Task.ref() | :pause
    field :askers, [GenServer.from()], default: []
    field :down, {integer(), integer()}
  end

  @typedoc "Entries that are new, those of each line in their order."
  @type fresh :: [Entry.t()]

  @doc "Nothing is known yet, and nobody follows."
  @spec new(Tape.t()) :: t()
  def new(%Tape{} = tape),
    do: %__MODULE__{
      tape: tape,
      subscribers: Subscribers.new(tape.session_id),
      jobs: :queue.new()
    }

  @doc "The line has read the Tape for the first time, up to here."
  @spec start(t(), last()) :: {fresh(), t()}
  def start(%__MODULE__{last: nil} = news, last), do: next(%{news | last: last}, [])

  @doc """
  Entries were written, and `last` are the last numbers of their lines then. Without entries
  that says how far somebody knows the lines.
  """
  @spec heard(t(), last(), [Entry.t()]) :: {fresh(), t()}
  def heard(%__MODULE__{} = news, last, entries), do: job(news, {:heard, last, entries})

  @doc "How far lines are, as was heard, if that still waits until something is read."
  @spec waiting(t()) :: [{Entry.line(), non_neg_integer()}]
  def waiting(%__MODULE__{jobs: jobs}),
    do: for({:heard, last, _entries} <- :queue.to_list(jobs), line <- last, do: line)

  @doc "Whether a line has written something, also if that still waits."
  @spec heard_of?(t(), Entry.line()) :: boolean()
  def heard_of?(%__MODULE__{last: last} = news, line),
    do: is_map_key(last, line) or List.keymember?(waiting(news), line, 0)

  @doc "The last number of each line in these entries."
  @spec last([Entry.t()]) :: last()
  def last(entries), do: put_last(%{}, entries)

  @doc """
  A process follows from now on, and has the entries in `seen`. With `:now` it wants of the
  other lines only what comes after this. The answer comes once it has what it lacks.
  """
  @spec subscribe(t(), pid(), Subscribers.seen(), :start | :now, GenServer.from()) ::
          {fresh(), t()}
  # Whoever follows from an entry on doesn't have to wait for the Tape.
  def subscribe(%__MODULE__{last: nil} = news, pid, seen, :start, from),
    do: {[], turn_away({:subscribe, pid, seen, :start, from}, news)}

  def subscribe(%__MODULE__{} = news, pid, seen, others, from),
    do: job(news, {:subscribe, pid, seen, others, from})

  @doc "A process that may follow is gone."
  @spec unsubscribe(t(), pid()) :: t()
  def unsubscribe(%__MODULE__{} = news, pid),
    do: %{news | subscribers: Subscribers.remove(news.subscribers, pid)}

  @doc "Sends the followers something of a line that is not on the Tape."
  @spec notice(t(), Entry.line(), term()) :: :ok
  def notice(%__MODULE__{subscribers: subscribers}, @main, notice),
    do: Subscribers.send_notice(subscribers, notice)

  def notice(%__MODULE__{subscribers: subscribers}, line, notice),
    do: Subscribers.send_fork_notice(subscribers, line, notice)

  @doc "Goes on with what the task has read. An error is for `storage_failed/1`, too."
  @spec have_read(t(), {:ok, [Entry.t()]} | {:error, term()}) :: {fresh(), t()}
  def have_read(%__MODULE__{} = news, {:ok, entries}) do
    fresh = fresh(news, entries)
    subscribers = Subscribers.send_entries(news.subscribers, entries)
    last = put_last(news.last, fresh)
    next(%{news | reading: nil, subscribers: subscribers, last: last}, [fresh])
  end

  # Whoever waits doesn't wait for the Tape to work again. A follower gets its entries then.
  def have_read(%__MODULE__{} = news, {:error, _reason}) do
    Process.send_after(self(), :read_news, @read_again)
    {[], %{news | reading: :pause} |> up_to_date() |> turn_away()}
  end

  @doc "Reads again, a while after that failed."
  @spec read_again(t()) :: {fresh(), t()}
  def read_again(%__MODULE__{reading: :pause} = news), do: next(%{news | reading: nil}, [])

  @doc """
  The storage has failed for some line. They try again and again, and this says when it is
  enough: `:over` once that goes on for a minute. A group that was written shows that it works
  again, and so does a while without an error.
  """
  @spec storage_failed(t()) :: {:goes_on | :over, t()}
  def storage_failed(%__MODULE__{} = news) do
    # Until the Tape was read nobody can say when what waits for that will have its turn.
    news = if news.last, do: news, else: turn_away(news)
    now = System.monotonic_time(:millisecond)

    since =
      case news.down do
        {since, last} -> if now - last < quiet(news.tape), do: since, else: now
        nil -> now
      end

    {if(now - since >= @given_up_after, do: :over, else: :goes_on), %{news | down: {since, now}}}
  end

  defp quiet(%Tape{opts: opts}) do
    case Keyword.get(opts, :timeout, 5_000) do
      :infinity -> @quiet
      timeout -> @quiet + timeout
    end
  end

  # What arrives, in its order

  defp job(news, job), do: next(%{news | jobs: :queue.in(job, news.jobs)}, [])

  # Followers that are behind come first, then what waits in line.
  defp next(%{last: %{} = last, reading: nil} = news, done) do
    case Subscribers.behind(news.subscribers, last) do
      nil -> take(up_to_date(news), done)
      seen -> done(read(news, seen), done)
    end
  end

  defp next(news, done), do: done(news, done)

  defp done(news, done), do: {done |> Enum.reverse() |> Enum.concat(), news}

  defp up_to_date(news) do
    Enum.each(news.askers, &GenServer.reply(&1, :ok))
    %{news | askers: []}
  end

  defp take(news, done) do
    case :queue.out(news.jobs) do
      {{:value, job}, jobs} ->
        {fresh, news} = work(%{news | jobs: jobs}, job)
        next(news, [fresh | done])

      {:empty, _jobs} ->
        done(news, done)
    end
  end

  defp work(news, {:subscribe, pid, seen, others, from}) do
    seen = if others == :now, do: Map.merge(news.last, seen), else: seen
    subscribers = Subscribers.add(news.subscribers, pid, seen)
    {[], %{news | subscribers: subscribers, askers: [from | news.askers]}}
  end

  # Some may have been read before the line told of them.
  defp work(news, {:heard, last, entries} = heard) do
    fresh = fresh(news, entries)

    cond do
      # Once that is read, this is known, too.
      missing?(news.last, last, fresh) ->
        {[], read(%{news | jobs: :queue.in_r(heard, news.jobs)}, news.last)}

      fresh == [] ->
        {[], %{news | down: nil}}

      true ->
        subscribers = Subscribers.send_entries(news.subscribers, fresh)
        last = put_last(news.last, fresh)
        {fresh, %{news | subscribers: subscribers, last: last, down: nil}}
    end
  end

  defp fresh(%{last: known}, entries),
    do: Enum.reject(entries, &(&1.number <= Map.get(known, &1.line, 0)))

  defp missing?(known, last, fresh) do
    counts = Enum.frequencies_by(fresh, & &1.line)

    Enum.any?(last, fn {line, number} ->
      Map.get(known, line, 0) + Map.get(counts, line, 0) < number
    end)
  end

  defp put_last(last, entries), do: Enum.reduce(entries, last, &Map.put(&2, &1.line, &1.number))

  # Reading takes long, so a task does it.
  defp read(%{tape: tape} = news, seen) do
    %Task{ref: ref} = Task.async(fn -> Crash.private(fn -> Storage.read(tape, seen) end) end)
    %{news | reading: ref}
  end

  defp turn_away(news) do
    {heard, others} =
      news.jobs |> :queue.to_list() |> Enum.split_with(&match?({:heard, _last, _new}, &1))

    Enum.reduce(others, %{news | jobs: :queue.from_list(heard)}, &turn_away/2)
  end

  defp turn_away({:subscribe, pid, seen, :start, from}, news) do
    GenServer.reply(from, :ok)
    %{news | subscribers: Subscribers.add(news.subscribers, pid, seen)}
  end

  # What needs to know where the lines are.
  defp turn_away({:subscribe, _pid, _seen, :now, from}, news) do
    GenServer.reply(from, {:error, :storage_down})
    news
  end
end
