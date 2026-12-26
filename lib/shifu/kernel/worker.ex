defmodule Shifu.Kernel.Worker do
  @moduledoc """
  A process that runs a call and reports its result.

  It is registered under the ID of the call before anything happens, so that the
  agent finds it again after a restart. It keeps the result until the agent says
  that it is on the Tape.

  A worker does nothing until `begin/1`. The agent monitors it first, so it
  learns why a worker dies, however soon that is.

  The function of the tool may receive messages of its own, so nothing is sent to a
  worker while that runs. How far it is stands beside its name.
  """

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

  @doc false
  @spec child_spec(job()) :: Supervisor.child_spec()
  def child_spec(job),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [job]}, restart: :temporary}

  @doc "Starts the process. Returns once it is registered."
  @spec start_link(job()) :: {:ok, pid()}
  def start_link(job), do: :proc_lib.start_link(__MODULE__, :init, [job])

  @doc "The worker of a call with its deadline and how far it is, if there is one."
  @spec find(Names.key()) :: {pid(), {integer() | :infinity, stage()}} | nil
  def find(name), do: Names.lookup(name)

  @doc "Has a worker start its work."
  @spec begin(pid()) :: :ok
  def begin(pid) do
    send(pid, {__MODULE__, :begin})
    :ok
  end

  @doc """
  Has a worker go on for another agent.

  It begins now if the agent before this one didn't get to that, and reports again
  if that one may have missed it. A worker that is still running will report by
  itself.
  """
  @spec attach(pid(), stage()) :: :ok
  def attach(pid, :waiting), do: begin(pid)
  def attach(_pid, :running), do: :ok

  def attach(pid, :done) do
    send(pid, {__MODULE__, :report})
    :ok
  end

  @doc "Lets a worker go whose result is on the Tape."
  @spec release(pid()) :: :ok
  def release(pid) do
    send(pid, {__MODULE__, :written})
    :ok
  end

  @doc """
  Ends a worker, and returns its result if that was there first.

  Nothing comes from it afterwards. One that is done is asked once more: its report
  may have come when the agent couldn't take it.
  """
  @spec halt({pid(), reference()}, stage() | nil) :: result() | nil
  def halt({pid, monitor} = worker, :done) do
    send(pid, {__MODULE__, :report})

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

  @doc false
  @spec init(job()) :: :ok
  def init(job) do
    {:ok, _registry} = Registry.register(Shifu.Registry, job.name, {job.deadline, :waiting})
    :proc_lib.init_ack({:ok, self()})

    receive do
      {__MODULE__, :begin} -> :ok
    end

    at(job, :running)
    result = run(job)
    # First this, then the report: an agent that still finds it running gets that.
    at(job, :done)
    keep(job, result)
  end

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

  defp keep(job, result) do
    # A cast doesn't mind that the agent is restarting.
    GenServer.cast(job.agent, {:result, self(), result})

    receive do
      {__MODULE__, :report} -> keep(job, result)
      {__MODULE__, :written} -> :ok
    end
  end
end
