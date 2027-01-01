defmodule Shifu.Kernel.Run do
  @moduledoc """
  The process of the open foreground Run or the permanent background Run of a line.

  It has the plugins say what comes next, and look at how the calls of the Run have ended.
  That may take long, or go on forever, and a stop has to end it all the same. So it isn't
  done by the `Shifu.Kernel.Thread`, which says what is due and writes what comes of it. There
  is one of these processes from when a foreground Run starts until it finishes, and another
  one for background calls throughout the life of the line. They are started again if they break.

  It has no state of its own. Whatever it is to work on comes with the job, see
  `Shifu.Kernel.Job`.
  """

  use GenServer, restart: :temporary

  alias Shifu.Kernel.Crash

  @doc "Starts one under the supervisor `workers`. Exits if that isn't there."
  @spec start(Supervisor.supervisor(), pid()) :: {:ok, pid()} | {:error, term()}
  def start(workers, thread), do: DynamicSupervisor.start_child(workers, {__MODULE__, thread})

  @doc false
  @spec start_link(pid()) :: GenServer.on_start()
  def start_link(thread), do: GenServer.start_link(__MODULE__, thread)

  @doc "Has it work on something. The thread gets `{ref, result}`, as from a task."
  @spec work(pid(), (-> term())) :: reference()
  def work(run, fun) do
    ref = make_ref()
    :ok = GenServer.cast(run, {:work, ref, fun})
    ref
  end

  @doc "Ends it, whatever it is at."
  @spec stop(pid()) :: :ok
  def stop(run) do
    Process.exit(run, :shutdown)
    :ok
  end

  @impl GenServer
  def init(thread) do
    # As in a task: whoever ends what is left under a supervisor looks at whose it is.
    Process.put(:"$callers", [thread])
    {:ok, thread}
  end

  @impl GenServer
  def handle_cast({:work, ref, fun}, thread) do
    send(thread, {ref, Crash.private(fun)})
    {:noreply, thread}
  end

  # The answer of a plugin that it was told not to wait for.
  @impl GenServer
  def handle_info(_late, thread), do: {:noreply, thread}

  # What it works on has the Session.
  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:message, _message} -> {:message, :hidden}
      {:log, _events} -> {:log, []}
      {:reason, reason} -> {:reason, Crash.without_args(reason)}
      other -> other
    end)
  end
end
