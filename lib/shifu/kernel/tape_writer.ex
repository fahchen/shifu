defmodule Shifu.Kernel.TapeWriter do
  @moduledoc """
  The process that reads and writes the Tape of a Session. Nothing else calls
  `Shifu.Kernel.Storage`.

  Storage may take its time, and then only this process waits. The agent and the lines
  ask with a message and go on, see `Shifu.Kernel.Requests`. How long it may take is up
  to the adapter, see `Shifu.Tape`.

  It takes one request at a time.
  """

  use GenServer
  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Index
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.Tape

  typed_structor do
    field :session_id, String.t(), enforce: true
    field :tape, Tape.t(), enforce: true
  end

  @type request ::
          {:load, State.t()}
          | {:index, State.t()}
          | {:plugin_list, Entry.line()}
          | {:target, State.t(), Entry.from()}
          | {:inputs, Entry.call_id()}
          | {:append, Entry.line(), non_neg_integer(), [Entry.t(), ...]}
          | {:read, Tape.seen()}
          | {:save_snapshot, State.t()}

  @doc """
  Starts the process.

    * `:id` - of the Session
    * `:tape` - where the entries are
    * `:hibernate_after` - milliseconds without a message
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :id)
    idle = Keyword.take(opts, [:hibernate_after])
    name = Names.via({:tape_writer, session_id})
    GenServer.start_link(__MODULE__, opts, [name: name] ++ idle)
  end

  @impl GenServer
  def init(opts),
    do: {:ok, %__MODULE__{session_id: opts[:id], tape: Keyword.fetch!(opts, :tape)}}

  @impl GenServer
  def handle_call(request, _from, writer),
    do: {:reply, Crash.private(fn -> perform(request, writer.tape) end), writer}

  # What an adapter has left behind.
  @impl GenServer
  def handle_info(_late, writer), do: {:noreply, writer}

  # The entries and the options of the storage are not for a log.
  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, writer} -> {:state, %{session_id: writer.session_id}}
      {:message, _message} -> {:message, :hidden}
      {:log, _events} -> {:log, []}
      {:reason, reason} -> {:reason, Crash.without_args(reason)}
    end)
  end

  defp perform({:load, initial}, tape), do: Storage.load(tape, initial)
  defp perform({:plugin_list, line}, tape), do: Storage.plugin_list(tape, line)

  defp perform({:index, initial}, tape) do
    with {:ok, state, steps, _last} <- Storage.load(tape, initial),
         do: {:ok, steps |> Enum.reduce(state, &State.record(&2, &1)) |> Index.of()}
  end

  defp perform({:inputs, call_id}, tape), do: Storage.inputs(tape, call_id)

  # What a rewind to a position, or a fork from there, needs to know of the line there.
  defp perform({:target, initial, from}, tape) do
    with {:ok, state, steps, _last} <- Storage.load(tape, initial, from) do
      %{session: session} = Enum.reduce(steps, state, &State.record(&2, &1))
      calls = for {id, %{outcome: nil}} <- session.calls, do: id

      target = %{run?: session.run != nil, calls: Enum.sort(calls), list: session.configured}
      {:ok, Map.put(target, :from, from)}
    end
  end

  defp perform({:append, line, expected, entries}, tape),
    do: Storage.append(tape, line, expected, entries)

  defp perform({:read, seen}, tape), do: Storage.read(tape, seen)
  defp perform({:save_snapshot, state}, tape), do: Storage.save_snapshot(tape, state)
end
