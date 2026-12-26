defmodule Shifu.Kernel.Worker do
  @moduledoc """
  A process that runs a call and reports its result.

  It is registered under the ID of the call before anything happens, so that the
  agent finds it again after a restart. It keeps the result until the agent says
  that it is on the Tape.

  A worker does nothing until `begin/1`. The agent monitors it first, so it
  learns why a worker dies, however soon that is.

  The function of the tool runs in this process and not in a task of its own, so
  that ending the one ends the other, whatever the function traps. It may receive
  messages of its own, so nothing is sent to a worker while that runs. How far it
  is stands beside its name. Messages that the function leaves behind are dropped.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Names

  @typedoc """
    * `agent` - gets `{:result, pid, result}` as a cast
    * `name` - of the call
    * `run` - does the work
    * `deadline` - when it has taken too long, in monotonic milliseconds
  """
  @type job :: %{
          agent: Shifu.agent(),
          name: Names.key(),
          run: (-> result()),
          deadline: integer() | :infinity
        }

  @typedoc "How a call ended, and what to write along with that."
  @type result :: {:ok | :error | :unknown, term(), added :: [Entry.t()]}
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
  Has a worker go on for another agent.

  It begins now if the agent before this one didn't get to that, and reports again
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
  Ends a worker, and returns its result if that was there first.

  Nothing comes from it afterwards. One that is done is asked once more: its report
  may have come when the agent couldn't take it.
  """
  @spec halt({pid(), reference()}, stage() | nil) :: result() | nil
  def halt({pid, monitor} = worker, :done) do
    :ok = attach(pid, :done)

    receive do
      {:"$gen_cast", {:result, ^pid, result}} -> halt(worker, nil) || result
      {:DOWN, ^monitor, :process, ^pid, _reason} -> last_result(pid, nil)
    end
  end

  def halt({pid, monitor}, _not_done) do
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end

    last_result(pid, nil)
  end

  # It may have reported more than once.
  defp last_result(pid, result) do
    receive do
      {:"$gen_cast", {:result, ^pid, result}} -> last_result(pid, result)
    after
      0 -> result
    end
  end

  @doc "What to write for a process that ended with `reason`."
  @spec crashed(term()) :: result()
  def crashed(reason), do: {:error, {:exit, Crash.text(:exit, reason)}, []}

  @impl GenServer
  def init(job), do: {:ok, {:waiting, job}}

  # Tagged, because others send to this process as well, for the tool. Each may come
  # twice: from an agent, and from the one after it.

  @impl GenServer
  def handle_cast({__MODULE__, :begin}, {:waiting, job}) do
    at(job, :running)
    result = run(job)
    # First this, then the report: an agent that still finds it running gets that.
    at(job, :done)
    report(job.agent, result)
    {:noreply, {:done, job.agent, result}}
  end

  def handle_cast({__MODULE__, :report}, {:done, agent, result} = state) do
    report(agent, result)
    {:noreply, state}
  end

  def handle_cast({__MODULE__, :written}, {:done, _agent, _result} = state),
    do: {:stop, :normal, state}

  def handle_cast(_other, state), do: {:noreply, state}

  # Whatever is meant for the tool comes too late. None of it may end this process,
  # which has a result to keep.

  @impl GenServer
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

  # A cast doesn't mind that the agent is restarting.
  defp report(agent, result), do: GenServer.cast(agent, {:result, self(), result})

  defp at(job, stage) do
    {_new, _old} =
      Registry.update_value(Shifu.Registry, job.name, fn {deadline, _stage} ->
        {deadline, stage}
      end)

    :ok
  end

  # Caught here and not left to the monitor, so that the reason isn't lost if the
  # agent is restarting.
  defp run(job) do
    job.run.()
  catch
    kind, reason ->
      text = Crash.text(kind, reason, __STACKTRACE__)
      trace = Exception.format_stacktrace(Crash.without_args(__STACKTRACE__))
      Logger.error("the call #{inspect(job.name)} broke: #{text}\n#{trace}")
      {:error, {:exit, text}, []}
  end
end
