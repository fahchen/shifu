defmodule Shifu.Kernel.TapeWriter do
  @moduledoc """
  The process that reads and writes the Tape of a Session. Nothing else calls
  `Shifu.Kernel.Storage`.

  Storage may hang, and then only this process does. The agent asks with a message
  and goes on, see `Shifu.Kernel.Requests`. Before this process starts on a
  request, and before each further part of a read, it says so: the time limit of
  the agent runs from there, so what waited in line doesn't count.

  It takes one request at a time. Whether it is busy stands beside its name, so an
  agent that started again knows that there is something to wait for.
  """

  use GenServer
  use TypedStructor

  alias Shifu.Kernel.Crash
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
          | {:append, non_neg_integer(), [Shifu.Entry.t(), ...]}
          | {:read, Shifu.Entry.position()}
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
    name = Names.via({:tape_writer, session_id}, :idle)
    GenServer.start_link(__MODULE__, opts, [name: name] ++ idle)
  end

  @impl GenServer
  def init(opts),
    do: {:ok, %__MODULE__{session_id: opts[:id], tape: Keyword.fetch!(opts, :tape)}}

  @impl GenServer
  def handle_call(request, {caller, _tag}, writer) do
    at_work = fn -> send(caller, {__MODULE__, :at_work, self()}) end
    mark(writer, :busy)
    at_work.()
    answer = Crash.private(fn -> perform(request, writer.tape, at_work) end)
    mark(writer, :idle)
    {:reply, answer, writer}
  end

  # An adapter that ran into a timeout and got its answer after that.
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

  defp perform({:load, initial}, tape, at_work), do: Storage.load(tape, initial, at_work)

  defp perform({:append, expected, entries}, tape, _at_work),
    do: Storage.append(tape, expected, entries)

  defp perform({:read, from}, tape, at_work), do: Storage.read(tape, from, at_work)
  defp perform({:save_snapshot, state}, tape, _at_work), do: Storage.save_snapshot(tape, state)

  defp mark(writer, mark) do
    {_new, _old} =
      Registry.update_value(Shifu.Registry, {:tape_writer, writer.session_id}, fn _was -> mark end)

    :ok
  end
end
