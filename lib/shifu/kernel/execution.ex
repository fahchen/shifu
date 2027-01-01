defmodule Shifu.Kernel.Execution do
  @moduledoc """
  Something of a plugin that is run in a task, a call of one of its tools or a callback,
  with all tries it takes.

  The `Shifu.Kernel.Plugin` that has it run keeps this in its state, and shows it the
  messages it gets with `news/2`. It never waits for the task, not even to end it.

  ## States

    * `:running` - the task is at it
    * `{:ending, outcome}` - it is being killed, and that is the outcome unless it has one
      by then
    * `:in_question` - it died without a word. Its supervisor may be closing, or it broke:
      whoever started this finds out, and says `broke/2` then.
    * `:waiting` - for the next try
    * `:blocked` - the supervisor of the tasks isn't there. That is tried again, and isn't
      counted.

  ## Tries

  An outcome is a failure if it is an `:error`: an exception, an exit, a time limit and
  what the function itself says. Only the last one counts, so whoever asked hears of
  nothing else but `:retrying`. The reason says whether another try is any use, see
  `t:Shifu.Tool.failure/0`. A stop changes neither a result nor a failure that was there
  first.

  If whatever waits for it breaks, it is interrupted, see `interrupt/1`. That is one failure
  more, unless the job has `:resend`.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.PluginCrash

  # In milliseconds, until a task is started again for which there was no supervisor.
  @soon 10

  @typedoc """
    * `id` - who asked knows it by that
    * `run` - does the work, and mustn't raise. It gets the number of the try, from 1.
    * `timeout` - of each try
    * `retry_delay` - before the second try, twice as long before each after that
    * `max_retry_delay` - the longest wait, unless `retry_delay` is longer. If the reason
      asks for more, there is no other try.
    * `failures` - how often it has failed before this
    * `resend` - to be interrupted is no failure
    * `blame` - only of a callback: the crash it is if it takes too long or its task breaks,
      without the reason
  """
  @type job :: %{
          required(:id) => term(),
          required(:run) => (pos_integer() -> outcome()),
          required(:timeout) => timeout(),
          required(:max_retries) => non_neg_integer(),
          required(:retry_delay) => non_neg_integer(),
          required(:max_retry_delay) => non_neg_integer(),
          optional(:failures) => non_neg_integer(),
          optional(:resend) => boolean(),
          optional(:blame) => PluginCrash.t()
        }

  @typedoc """
  How it ended, and what to write along with that or to do instead. For a callback that is
  the answer or the crash, and what to tell the application.
  """
  @type outcome ::
          {:ok | :error | :unknown | :cancelled, term(),
           added :: [Entry.t()] | Shifu.Kernel.ModelRewind.wanted() | [notice :: term()]}
          | {:interrupted, failures :: non_neg_integer(), []}

  @typedoc """
    * `{:done, outcome}` - that was it
    * `{:retrying, reason, execution}` - a try has failed, and there is going to be another
    * `{:gone, reason, execution}` - the task is, and nothing here tells why
    * `{:goes_on, execution}` - it still runs, or waits
    * `:none` - the message is about something else
  """
  @type news ::
          {:done, outcome()}
          | {:retrying, term(), t()}
          | {:gone, term(), t()}
          | {:goes_on, t()}
          | :none

  @typep state :: :running | {:ending, outcome()} | :in_question | :waiting | :blocked

  typed_structor do
    @typedoc """
      * `try` - the one that goes on, or comes next
      * `since` - when this try began, in monotonic milliseconds
      * `timer` - its time limit, or until the next one
      * `stop?` - there is to be no other try
      * `interrupted?` - nor here
    """

    field :supervisor, Supervisor.supervisor(), enforce: true
    field :job, job(), enforce: true
    field :state, state(), default: :blocked
    field :try, pos_integer(), default: 1
    field :task, Task.t()
    field :since, integer()
    field :timer, reference()
    field :stop?, boolean(), default: false
    field :interrupted?, boolean(), default: false
  end

  @doc "Starts the first try under a `Task.Supervisor`."
  @spec start(Supervisor.supervisor(), job()) :: t()
  def start(supervisor, job) do
    failures = Map.get(job, :failures, 0)
    attempt(%__MODULE__{supervisor: supervisor, job: job, try: failures + 1})
  end

  @doc "What a message says about it."
  @spec news(t(), message :: term()) :: news()
  def news(%__MODULE__{task: %Task{ref: ref}} = execution, {ref, outcome}) do
    Process.demonitor(ref, [:flush])
    # A result that was there first counts, whoever wanted to end it.
    judge(execution, outcome)
  end

  def news(%__MODULE__{task: %Task{ref: ref}} = execution, {:DOWN, ref, :process, _pid, reason}) do
    case execution.state do
      {:ending, outcome} ->
        judge(execution, outcome)

      :running ->
        {:gone, reason, %{no_timer(execution) | task: nil, state: :in_question}}
    end
  end

  def news(%__MODULE__{timer: timer} = execution, {:timeout, timer, __MODULE__}) do
    execution = %{execution | timer: nil}

    if execution.state == :running,
      do: {:goes_on, kill(execution, too_long(execution))},
      else: {:goes_on, attempt(execution)}
  end

  def news(%__MODULE__{}, _message), do: :none

  @doc "Goes on with a task that broke, for the reason that `:gone` gave."
  @spec broke(t(), term()) :: news()
  def broke(%__MODULE__{state: :in_question} = execution, reason),
    do: judge(execution, taken_down(execution, reason))

  defp too_long(%{job: %{blame: blame}}), do: {:error, %{blame | reason: :timeout}, []}
  defp too_long(_of_a_call), do: {:error, :timeout, []}

  defp taken_down(%{job: %{blame: blame}}, reason),
    do: {:error, %{blame | reason: {:exit, Crash.without_args(reason)}}, []}

  defp taken_down(_of_a_call, reason), do: crashed(reason)

  @doc "What becomes of a process that ended with `reason`."
  @spec crashed(term()) :: outcome()
  def crashed(reason), do: {:error, {:exit, Crash.text(:exit, reason)}, []}

  @doc "Ends it, unless it is over or failing already. Then there is no other try."
  @spec stop(t()) :: news()
  def stop(%__MODULE__{state: state} = execution) when state in [:waiting, :blocked] do
    _none = no_timer(execution)
    {:done, {:cancelled, nil, []}}
  end

  def stop(%__MODULE__{state: :running} = execution),
    do: {:goes_on, kill(%{execution | stop?: true}, {:cancelled, nil, []})}

  def stop(%__MODULE__{} = execution), do: {:goes_on, %{execution | stop?: true}}

  @doc """
  Ends it because whatever waits for it is gone. It is over with what was there first, or it
  is `:interrupted`, with how often it has failed by then.
  """
  @spec interrupt(t()) :: news()
  def interrupt(%__MODULE__{state: state} = execution) when state in [:waiting, :blocked] do
    _none = no_timer(execution)
    {:done, {:interrupted, execution.try - 1, []}}
  end

  def interrupt(%__MODULE__{state: :running} = execution),
    do: {:goes_on, kill(%{execution | interrupted?: true}, interrupted(execution))}

  def interrupt(%__MODULE__{} = execution), do: {:goes_on, %{execution | interrupted?: true}}

  defp interrupted(%{try: try, job: job}),
    do: {:interrupted, if(job[:resend], do: try - 1, else: try), []}

  @doc """
  Changes the time limit, of this try and of those to come. It counts from when the try
  began, so one that is over is over right away.
  """
  @spec set_timeout(t(), timeout()) :: t()
  def set_timeout(%__MODULE__{} = execution, timeout) do
    execution = put_in(execution.job.timeout, timeout)
    if execution.state == :running, do: time(no_timer(execution)), else: execution
  end

  @doc "Has one that waits for its next try begin with that now."
  @spec retry_now(t()) :: t()
  def retry_now(%__MODULE__{state: :waiting} = execution), do: attempt(no_timer(execution))
  def retry_now(%__MODULE__{} = execution), do: execution

  @doc "Ends it at once. Nobody hears of that."
  @spec kill(t()) :: :ok
  def kill(%__MODULE__{task: task} = execution) do
    _none = no_timer(execution)
    if task, do: Process.exit(task.pid, :kill)
    :ok
  end

  @doc "Ends the tasks under a supervisor whose owner is gone."
  @spec end_orphans(Supervisor.supervisor()) :: :ok
  def end_orphans(supervisor), do: end_orphans_of(Task.Supervisor.children(supervisor))

  # A task says who owns it only once it has the function to run, which its owner
  # may have sent and died right after. So look again at one that doesn't say yet.
  # It won't stay like that: without the function it ends by itself.
  defp end_orphans_of(pids) do
    case Enum.filter(pids, &silent?/1) do
      [] ->
        :ok

      silent ->
        Process.sleep(1)
        end_orphans_of(silent)
    end
  end

  # Whether it has yet to say who owns it. It is killed if it says and that is gone.
  defp silent?(pid) do
    with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
         {:"$callers", [owner | _callers]} <- List.keyfind(dictionary, :"$callers", 0) do
      unless Process.alive?(owner), do: Process.exit(pid, :kill)
      false
    else
      # It is gone, or has no `$callers` yet.
      nil -> Process.alive?(pid)
    end
  end

  # Tries

  defp attempt(%{job: %{run: run} = job, try: try} = execution) do
    task = Task.Supervisor.async_nolink(execution.supervisor, fn -> run.(try) end)
    # It holds the Session, which this needn't once there is no other try.
    job = if try > job.max_retries, do: %{job | run: nil}, else: job
    since = System.monotonic_time(:millisecond)
    time(%{execution | job: job, state: :running, task: task, since: since})
  catch
    :exit, _not_there -> %{execution | state: :blocked, timer: timer(@soon)}
  end

  defp judge(execution, {:error, reason, _added} = outcome) do
    execution = no_timer(execution)

    case delay(execution, reason) do
      nil ->
        {:done, outcome}

      _delay when execution.interrupted? ->
        {:done, {:interrupted, execution.try, []}}

      delay ->
        next = %{execution | state: :waiting, task: nil, try: execution.try + 1}
        {:retrying, reason, %{next | timer: timer(delay)}}
    end
  end

  defp judge(execution, outcome) do
    _none = no_timer(execution)
    {:done, outcome}
  end

  defp delay(%{stop?: true}, _reason), do: nil
  defp delay(%{try: try, job: %{max_retries: max}}, _reason) when try > max, do: nil
  defp delay(_execution, {:no_retry, _reason}), do: nil

  defp delay(execution, {:retry_after, ms, _reason}) when is_integer(ms),
    do: if(ms <= execution.job.max_retry_delay, do: max(ms, delay(execution)))

  defp delay(execution, _reason), do: delay(execution)

  defp delay(%{try: try, job: %{retry_delay: delay, max_retry_delay: max}}),
    do: min(delay * Integer.pow(2, try - 1), max(delay, max))

  # The last word is its `:DOWN`.
  defp kill(execution, outcome) do
    execution = no_timer(execution)
    Process.exit(execution.task.pid, :kill)
    %{execution | state: {:ending, outcome}}
  end

  defp time(%{job: %{timeout: :infinity}} = execution), do: execution

  defp time(%{job: %{timeout: timeout}, since: since} = execution) do
    timer = :erlang.start_timer(since + timeout, self(), __MODULE__, abs: true)
    %{execution | timer: timer}
  end

  defp timer(delay), do: :erlang.start_timer(delay, self(), __MODULE__)

  defp no_timer(%{timer: nil} = execution), do: execution

  defp no_timer(%{timer: timer} = execution) do
    _left = Process.cancel_timer(timer)
    %{execution | timer: nil}
  end
end
