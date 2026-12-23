defmodule Shifu.Kernel.Worker do
  @moduledoc """
  A process that runs one callback of an executor and reports the result.

  A worker that runs a call is registered under the ID of the call before
  anything happens, so that the agent finds it again after a restart. It keeps
  the result until the agent says that it is on the Tape.
  """

  alias Shifu.Kernel.Names

  @typedoc """
    * `agent` - gets `{tag, pid, result}` as a cast
    * `tag` - what the result is for
    * `run` - does the work
    * `name` - makes it a worker that is found again and keeps its result
  """
  @type job :: %{
          agent: Shifu.agent(),
          tag: term(),
          run: (() -> term()),
          name: Names.key() | nil
        }

  @doc false
  @spec child_spec(job()) :: Supervisor.child_spec()
  def child_spec(job),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [job]}, restart: :temporary}

  @doc "Starts the work. Returns once the process is registered."
  @spec start_link(job()) :: {:ok, pid()}
  def start_link(job), do: :proc_lib.start_link(__MODULE__, :init, [job])

  @doc "Has a worker report again, to an agent that may have missed the result."
  @spec attach(pid()) :: :ok
  def attach(pid) do
    send(pid, {__MODULE__, :report})
    :ok
  end

  @doc "Lets a worker go whose result is on the Tape."
  @spec release(pid()) :: :ok
  def release(pid) do
    send(pid, {__MODULE__, :written})
    :ok
  end

  @doc false
  @spec init(job()) :: :ok
  def init(%{name: nil} = job) do
    :proc_lib.init_ack({:ok, self()})
    report(job, job.run.())
  end

  def init(job) do
    {:ok, _registry} = Registry.register(Shifu.Registry, job.name, nil)
    :proc_lib.init_ack({:ok, self()})
    keep(job, job.run.())
  end

  defp keep(job, result) do
    report(job, result)

    receive do
      {__MODULE__, :report} -> keep(job, result)
      {__MODULE__, :written} -> :ok
    end
  end

  # A cast doesn't mind that the agent is restarting.
  defp report(job, result), do: GenServer.cast(job.agent, {job.tag, self(), result})
end
