defmodule Shifu.Kernel.ToolRunner do
  @moduledoc """
  A process that runs a call and reports its result.

  It is registered under the ID of the call before anything happens, so that the
  branch finds it again after a restart. It keeps the result until the branch says
  that it is on the Tape.

  A worker does nothing until `begin/1`. The branch monitors it first, so it
  learns why a worker dies, however soon that is.

  The function of the tool runs in this process and not in a task of its own, so
  that ending the one ends the other, whatever the function traps. It may receive
  messages of its own, so nothing is sent to a worker while that runs. How far it
  is stands beside its name. Messages that the function leaves behind are dropped.

  If the function breaks, this process goes on, because it has that to report. So it
  ends what the function was linked to, as the end of a process of its own would.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Names

  @typedoc """
    * `branch` - gets `{:result, pid, result}` as a cast
    * `name` - of the call
    * `run` - does the work
    * `deadline` - when it has taken too long, in monotonic milliseconds
  """
  @type job :: %{
          branch: GenServer.server(),
          name: Names.key(),
          run: (-> result()),
          deadline: integer() | :infinity
        }

  @typedoc "How a call ended, and what to write along with that or to do instead."
  @type result ::
          {:ok | :error | :unknown | :cancelled, term(),
           added :: [Entry.t()] | Shifu.Kernel.ModelRewind.wanted()}
  @type stage :: :waiting | :running | :done

  @doc "Starts the process. Returns once it is registered."
  @spec start_link(job()) :: GenServer.on_start()
  def start_link(job),
    do: GenServer.start_link(__MODULE__, job, name: Names.via(job.name, {job.deadline, :waiting}))

  @doc "The worker of a call with its deadline and how far it is, if there is one."
  @spec find(Names.key()) :: {pid(), {integer() | :infinity, stage()}} | nil
  def find(name), do: Names.lookup(name)

  @doc "Has a worker start its work."
  @spec begin(pid()) :: :ok
  def begin(pid), do: GenServer.cast(pid, {__MODULE__, :begin})

  @doc """
  Has a worker go on for another branch.

  It begins now if the branch before this one didn't get to that, and reports again
  if that one may have missed it. A worker that is still running will report by
  itself.
  """
  @spec attach(pid(), stage()) :: :ok
  def attach(pid, :waiting), do: begin(pid)
  def attach(_pid, :running), do: :ok
  def attach(pid, :done), do: GenServer.cast(pid, {__MODULE__, :report})

  @doc "Lets a worker go whose result is on the Tape."
  @spec release(pid()) :: :ok
  def release(pid), do: GenServer.cast(pid, {__MODULE__, :written})

  @doc """
  Ends the worker of a call, unless it has a result.

    * `{:ok, result}` - it was done
    * `:ended` - it wasn't, and now it doesn't run any more
    * `:gone` - there is none. If one was there, it has said how it ended.
  """
  @spec halt(Supervisor.supervisor(), Names.key()) :: {:ok, result()} | :ended | :gone
  def halt(supervisor, name) do
    case find(name) do
      nil ->
        :gone

      {pid, {_deadline, :done}} ->
        result(pid)

      {pid, _not_done} ->
        # At once, even if the tool traps exits. The supervisor knows when it is over.
        Process.exit(pid, :kill)
        forget(supervisor, pid)
        :ended
    end
  end

  # The supervisor may be gone, or be ending all of its processes.
  defp forget(supervisor, pid) do
    _gone = DynamicSupervisor.terminate_child(supervisor, pid)
  catch
    :exit, _not_there -> :ok
  end

  defp result(pid) do
    {:ok, GenServer.call(pid, {__MODULE__, :result}, :infinity)}
  catch
    :exit, _gone -> :gone
  end

  @doc "What to write for a process that ended with `reason`."
  @spec crashed(term()) :: result()
  def crashed(reason), do: {:error, {:exit, Crash.text(:exit, reason)}, []}

  @impl GenServer
  def init(job), do: {:ok, {:waiting, job}}

  # Tagged, because others send to this process as well, for the tool. Each may come
  # twice: from a branch, and from the one after it.

  @impl GenServer
  def handle_cast({__MODULE__, :begin}, {:waiting, job}) do
    at(job, :running)
    result = run(job)
    # First this, then the report: a branch that still finds it running gets that.
    at(job, :done)
    report(job.branch, result)
    {:noreply, {:done, job.branch, result}}
  end

  def handle_cast({__MODULE__, :report}, {:done, branch, result} = state) do
    report(branch, result)
    {:noreply, state}
  end

  def handle_cast({__MODULE__, :written}, {:done, _branch, _result} = state),
    do: {:stop, :normal, state}

  def handle_cast(_other, state), do: {:noreply, state}

  # Whatever is meant for the tool comes too late. None of it may end this process,
  # which has a result to keep.

  @impl GenServer
  def handle_call({__MODULE__, :result}, _from, {:done, _branch, result} = state),
    do: {:reply, result, state}

  def handle_call(_request, _from, state), do: {:noreply, state}

  @impl GenServer
  def handle_info(_late, state), do: {:noreply, state}

  # No plugin has checked the arguments and the result for a log.
  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, state} -> {:state, elem(state, 0)}
      {:message, _message} -> {:message, :hidden}
      other -> other
    end)
  end

  # A cast doesn't mind that the branch is restarting.
  defp report(branch, result), do: GenServer.cast(branch, {:result, self(), result})

  defp at(job, stage) do
    {_new, _old} =
      Registry.update_value(Shifu.Registry, job.name, fn {deadline, _stage} ->
        {deadline, stage}
      end)

    :ok
  end

  # Caught here and not left to the monitor, so that the reason isn't lost if the
  # branch is restarting.
  defp run(job), do: run(job, linked())

  defp run(job, own) do
    job.run.()
  catch
    kind, reason ->
      text = Crash.text(kind, reason, __STACKTRACE__)
      trace = Exception.format_stacktrace(Crash.without_args(__STACKTRACE__))
      Logger.error("the call #{inspect(job.name)} broke: #{text}\n#{trace}")
      end_all(linked() -- own, exit_reason(kind, reason, Crash.without_args(__STACKTRACE__)))
      {:error, {:exit, text}, []}
  end

  # Before the function runs that is its supervisor, and the registry with its name.
  defp linked, do: self() |> Process.info(:links) |> elem(1)

  # One that traps exits gets a message instead, and an end that is `:normal` ends
  # nobody, both as with any other process.
  defp end_all(linked, reason) do
    for one <- linked do
      Process.unlink(one)
      :erlang.exit(one, reason)
    end
  end

  defp exit_reason(:exit, reason, _stacktrace), do: reason
  defp exit_reason(:error, reason, stacktrace), do: {reason, stacktrace}
  defp exit_reason(:throw, value, stacktrace), do: {{:nocatch, value}, stacktrace}
end
