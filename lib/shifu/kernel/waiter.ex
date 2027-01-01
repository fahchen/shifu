defmodule Shifu.Kernel.Waiter do
  @moduledoc """
  Waits for the plugins of a Session that starts, for whoever has started that.

  The thread tells it how asking them went, also one that has started again meanwhile, and
  maybe before anybody waits. It watches the supervisor of the Session, too, which may end
  without a word from the thread. It is there for one start, and ends with who began that.
  """

  use GenServer

  use TypedStructor

  typed_structor do
    field :caller, reference(), enforce: true
    field :answer, :ok | {:error, term()}
    field :session, {pid(), reference()}
    field :from, GenServer.from()
  end

  @doc "Starts one for the calling process. Without a link, which that would hear of."
  @spec start() :: {:ok, pid()}
  def start, do: GenServer.start(__MODULE__, self())

  @doc "Tells how asking the plugins went. Does nothing if nobody waits."
  @spec tell(pid() | nil, :ok | {:error, term()}) :: :ok
  def tell(nil, _answer), do: :ok
  def tell(waiter, answer), do: GenServer.cast(waiter, {:answer, answer})

  @doc """
  Waits until the plugins of the Session with that supervisor are there. A Session that can't
  start ends, and this returns once it has.
  """
  @spec await(pid(), pid(), timeout()) :: {:ok, pid()} | {:error, term()}
  def await(waiter, session, timeout \\ :infinity),
    do: GenServer.call(waiter, {:await, session}, timeout)

  @doc "Ends it, because there is nothing to wait for."
  @spec stop(pid()) :: :ok
  def stop(waiter), do: GenServer.stop(waiter)

  @impl GenServer
  def init(caller), do: {:ok, %__MODULE__{caller: Process.monitor(caller)}}

  @impl GenServer
  def handle_call({:await, pid}, from, state),
    do: answered(%{state | from: from, session: {pid, Process.monitor(pid)}})

  @impl GenServer
  def handle_cast({:answer, answer}, state), do: answered(%{state | answer: answer})

  @impl GenServer
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{caller: monitor} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, monitor, :process, _gone, reason}, %{session: {_pid, monitor}} = state) do
    GenServer.reply(state.from, state.answer || {:error, reason})
    {:stop, :normal, state}
  end

  defp answered(%{answer: :ok, session: {pid, _monitor}} = state) do
    GenServer.reply(state.from, {:ok, pid})
    {:stop, :normal, state}
  end

  # One that failed is told once the Session is gone.
  defp answered(state), do: {:noreply, state}
end
