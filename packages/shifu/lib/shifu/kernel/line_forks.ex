defmodule Shifu.Kernel.LineForks do
  @moduledoc """
  The processes of the forks that a line has opened, and what each was told.

  How a fork is, the Tape says, see `Shifu.Kernel.Lines`. This only says whether it has
  processes right now: an idle one needs none. What is to be done with them is decided in
  `Shifu.Kernel.ForkFlow`.

  Nothing here waits for a fork. It gets casts, and one that has to do something at once has
  a few seconds for that.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Forks
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names

  # In milliseconds, for a fork to write what it has open.
  @timeout 5_000
  # How often a fork that was killed as it started is started again.
  @kills 5

  typed_structor do
    @typedoc """
      * `line` - the one that the forks are of
      * `opts` - for the processes of a fork
      * `up` - those that have processes
      * `kills` - how often in a row each was killed as it started
      * `failed` - why each that kept breaking can't go on
      * `closing` - those that the application wants to have closed, and who waits for that
      * `ending` - why the line itself is to be closed, and all its forks before it
    """

    field :session_id, String.t(), enforce: true
    field :line, Entry.line(), enforce: true
    field :opts, keyword(), default: []
    field :up, %{optional(Entry.line()) => process()}, default: %{}
    field :kills, %{optional(Entry.line()) => pos_integer()}, default: %{}
    field :failed, %{optional(Entry.line()) => term()}, default: %{}
    field :closing, %{optional(Entry.line()) => [GenServer.from()]}, default: %{}
    field :ending, :closed | :rewound
  end

  @typedoc """
    * `pid` - the supervisor of its processes
    * `forks` - what that was started under
    * `told` - what it was asked to stop, and `:close` if it was asked to end for good
    * `ended?` - it is being ended from here
  """
  @type process :: %{
          pid: pid(),
          monitor: reference(),
          forks: pid() | nil,
          told: [Entry.call_id() | :all | :close],
          ended?: boolean()
        }

  @typedoc "What opens a fork: the arguments of its call, `nil` for one that is on the Tape."
  @type args :: map() | nil

  @typedoc "What to do first, which a process of the fork that comes later doesn't do again."
  @type first :: [{request :: term(), GenServer.from()}]

  @doc "The forks that have processes."
  @spec lines(t()) :: [Entry.line()]
  def lines(%__MODULE__{up: up}), do: Map.keys(up)

  @doc "The fork that has this supervisor."
  @spec find(t(), pid()) :: Entry.line() | nil
  def find(%__MODULE__{up: up}, pid),
    do: Enum.find_value(up, fn {fork, process} -> if process.pid == pid, do: fork end)

  @doc """
  Starts the processes of a fork that has none. `:unavailable` if that is to be tried
  again.
  """
  @spec start(t(), Entry.line(), args(), first()) :: {:ok, t()} | {:error, term(), t()}
  def start(%__MODULE__{} = forks, fork, args, first) do
    opened = %{parent: parent(forks), args: fn -> args end, first: {:atomics.new(1, []), first}}
    opts = [id: forks.session_id, line: fork, fork: opened] ++ forks.opts
    kills = Map.get(forks.kills, fork, 0)

    case Forks.start(parent(forks), opts) do
      {:ok, pid} ->
        process = %{
          pid: pid,
          monitor: Process.monitor(pid),
          forks: Names.whereis({:forks, parent(forks)}),
          told: [],
          ended?: false
        }

        {:ok,
         %{forks | up: Map.put(forks.up, fork, process), kills: Map.delete(forks.kills, fork)}}

      {:killed, _reason} when kills < @kills ->
        {:error, :unavailable, %{forks | kills: Map.put(forks.kills, fork, kills + 1)}}

      {_killed_or_error, reason} ->
        {:error, {:failed, reason}, forks}

      :unavailable ->
        {:error, :unavailable, forks}
    end
  end

  @doc "Takes note that a fork has read the Tape, and knows nothing of what it was told before."
  @spec ready(t(), Entry.line()) :: t()
  def ready(%__MODULE__{up: up} = forks, fork) when is_map_key(up, fork),
    do: put_in(forks.up[fork].told, [])

  def ready(%__MODULE__{} = forks, _gone), do: forks

  @doc "Takes note that a fork is at nothing, so what it is asked to stop next is something else."
  @spec stopped(t(), Entry.line()) :: t()
  def stopped(%__MODULE__{} = forks, fork),
    do: update_in(forks.up[fork].told, fn told -> Enum.filter(told, &(&1 == :close)) end)

  @doc "Gives a fork something to do, for a call. Told twice, it does it once."
  @spec work(t(), Entry.line(), Entry.call_id(), String.t()) :: :ok
  def work(%__MODULE__{} = forks, fork, id, text), do: cast(forks, fork, {:work, id, text})

  @doc """
  Has a fork stop whatever it is at, if that is for the call `id`, or `:all`. Once is enough.
  For a call it is then ended if it doesn't say so in time.
  """
  @spec stop_work(t(), Entry.line(), Entry.call_id() | :all) :: t()
  def stop_work(%__MODULE__{} = forks, fork, id),
    do: tell(forks, fork, id, {:stop_work, id})

  @doc "Has a fork write that it is closed, once what it is at has ended."
  @spec close(t(), Entry.line(), :closed | :rewound) :: t()
  def close(%__MODULE__{} = forks, fork, reason), do: tell(forks, fork, :close, {:close, reason})

  defp tell(%{up: up} = forks, fork, what, message) do
    case up do
      %{^fork => %{ended?: false, told: told}} ->
        if what in told do
          forks
        else
          :ok = cast(forks, fork, message)
          Process.send_after(self(), {:fork_timeout, fork, what}, @timeout)
          put_in(forks.up[fork].told, [what | told])
        end

      _not_there ->
        forks
    end
  end

  @doc "Ends the processes of a fork, which doesn't close it."
  @spec stop(t(), Entry.line()) :: t()
  def stop(%__MODULE__{up: up} = forks, fork) do
    case up do
      %{^fork => %{ended?: false, pid: pid}} ->
        :ok = Forks.stop(pid)
        put_in(forks.up[fork].ended?, true)

      _not_there ->
        forks
    end
  end

  @doc """
  Takes note that the processes of a fork are gone, and says whether it `:broke`. It didn't if
  it was ended from here, or all forks of the line have gone at once.
  """
  @spec gone(t(), Entry.line()) :: {:broke | :ended, t()}
  def gone(%__MODULE__{} = forks, fork) do
    {process, up} = Map.pop!(forks.up, fork)
    ended? = process.ended? or process.forks == nil or not Process.alive?(process.forks)
    {if(ended?, do: :ended, else: :broke), %{forks | up: up}}
  end

  @doc "Takes note that a fork can't go on."
  @spec failed(t(), Entry.line(), term()) :: t()
  def failed(%__MODULE__{} = forks, fork, reason),
    do: %{forks | failed: Map.put_new(forks.failed, fork, reason)}

  defp cast(forks, fork, message) do
    thread = {:thread, Names.line(forks.session_id, fork)}
    GenServer.cast(Names.via(thread), message)
  end

  defp parent(%{session_id: id, line: line}), do: Names.line(id, line)

  @doc """
  What a fork is opened with: the arguments of `Shifu.fork/3` as they are, and
  those of a tool whose `run` is `:fork` turned into the same.
  """
  @spec args(map()) :: map()
  def args(%{"task" => task} = args) do
    from = if args["blank"] == true, do: {Lines.main(), 0}
    told = %{text: task, from: from}
    if args["config"], do: Map.put(told, :config, args["config"]), else: told
  end

  def args(args), do: args
end
