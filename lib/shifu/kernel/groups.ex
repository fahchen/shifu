defmodule Shifu.Kernel.Groups do
  @moduledoc """
  Has the jobs of a line done, one at a time, see `Shifu.Kernel.Job`.

  A job asks plugins, or reads the Tape, so the thread hands it to another process: that of
  the Run for what belongs to the open one, otherwise a task. That process waits for the
  answers of plugins, and the thread for no one. It goes on with its messages, and hears
  through `news/2` what came of the job. As there is only one, nothing changes the state
  that a job was given but what nobody can prevent, such as a stop. Then the job is dropped,
  and what it was about is due once more.

  While the Session isn't ready, while the process of a plugin isn't there, and while the
  supervisor of these processes isn't, no job starts. A Session that is closed ends that one
  first, before any process of a plugin. So plugins that were asked had all their processes,
  and nothing else is written while they end.

  ## Plugins that break

  The process of a plugin tries a callback again after a while, and the job waits for that.
  So one that ends with a crash has had all tries. The plugin is given up then, see
  `Shifu.Kernel.Runtime.give_up/2`: if the line goes on without it, the job starts over,
  and nobody hears of the crash. Otherwise the crash is what came of the job.

  Before a job, plugins catch up with what is on the Tape, see `Shifu.Kernel.Replay`. If a
  plugin breaks on it, all of it is tried again after a while.
  """

  use TypedStructor

  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Job
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Plugin
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.Replay
  alias Shifu.Kernel.Run
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.State

  typed_structor do
    @typedoc """
    What goes on.

      * `job` - `:replay` while plugins catch up
      * `by` - who does it, `nil` while it waits
      * `timer` - until it is tried again
    """

    field :job, Job.t() | :replay, enforce: true
    field :by, Task.t() | Replay.t() | {pid(), reference()}
    field :timer, reference()
  end

  # In milliseconds, until something is tried again that couldn't start.
  @soon 10

  @typedoc """
    * `{:done, job, result, runtime}` - what came of a job. If its draft has entries, they are
      to be written. The answer `{:crash, crash}` means that a plugin was given up, or had its
      one try, or can't catch up with the Tape.
    * `{:ok, runtime}` - it was about what goes on, and there is nothing to do yet
    * `:none` - the message is about something else
  """
  @type news :: {:done, Job.t() | :replay, Job.result(), Runtime.t()} | {:ok, Runtime.t()} | :none

  @doc "Starts a job, or first has the plugins catch up. Then the job is still to be started."
  @spec start(Runtime.t(), Job.t()) :: news()
  def start(%Runtime{group: nil} = runtime, %Job{} = job) do
    cond do
      Job.only_reads?(job) -> {:ok, hand_over(runtime, job)}
      runtime.behind != nil -> replay(Runtime.put_back(runtime, job))
      there?(runtime) -> {:ok, hand_over(runtime, %{job | begun?: true})}
      true -> {:ok, wait(Runtime.put_back(runtime, job), :replay, @soon)}
    end
  end

  # On a new line the processes of the plugins come one after the other, and the first ones
  # needn't be asked for nothing until all are there. One that only brings tools isn't asked.
  defp there?(%{kernel: kernel} = runtime) do
    line = Runtime.line(runtime)

    [:propose, :prepare_entry, :revise_entry, :check_entry, :apply_entry]
    |> Enum.flat_map(&State.plugins(kernel, &1))
    |> Enum.all?(&(Names.whereis({:plugin, line, PluginConfig.id(&1)}) != nil))
  end

  # What is done gets a copy of what its function refers to, so not the whole runtime.
  defp hand_over(runtime, job) do
    draft = draft(runtime, job)
    context = context(runtime)
    # The arguments of a function are not for a log.
    fun = fn -> Crash.private(fn -> compute(job, draft, context) end) end

    case doer(runtime, job) do
      :task ->
        task = Task.Supervisor.async_nolink(workers(runtime), fun)
        %{runtime | group: %__MODULE__{job: job, by: task}}

      :run ->
        %{run: {pid, _monitor}} = runtime = with_run(runtime)
        %{runtime | group: %__MODULE__{job: job, by: {pid, Run.work(pid, fun)}}}
    end
  catch
    # Their supervisor isn't there.
    :exit, _reason -> wait(Runtime.put_back(runtime, job), :replay, @soon)
  end

  defp doer(%{kernel: %{session: session}}, job) do
    foreground? =
      case Job.call_id(job) do
        nil -> job.about == :look
        id -> session.calls[id].mode == :foreground
      end

    if foreground? and match?(%{stopping: false}, session.run), do: :run, else: :task
  end

  defp with_run(%{run: nil} = runtime) do
    {:ok, pid} = Run.start(workers(runtime), self())
    %{runtime | run: {pid, Process.monitor(pid)}}
  end

  defp with_run(runtime), do: runtime

  defp workers(runtime), do: Names.via({:workers, Runtime.line(runtime)})

  defp draft(%{kernel: state} = runtime, %{once?: once?}) do
    line = Runtime.line(runtime)
    draft = Draft.new(state, Runtime.now(), &ask(line, once?, &1, &2, &3, &4))
    %{draft | fresh?: runtime.idle?}
  end

  defp context(%{list: list} = runtime) do
    %{
      tape: runtime.tape,
      initial: runtime.initial,
      list: with({data, _base} <- list, do: data),
      new_input?: runtime.new_input?
    }
  end

  # Where the job is done

  defp compute(job, draft, context) do
    {:done, Job.compute(job, draft, context)}
  catch
    :throw, {__MODULE__, :gone} -> :gone
  end

  # What a draft asks a plugin with, see `t:Shifu.Kernel.Draft.ask/0`.
  defp ask(line, once?, plugin, callback, args, check) do
    job = Callback.job(plugin, callback, args, check)
    job = if once?, do: %{job | max_retries: 0}, else: job

    case ask(Names.via({:plugin, line, PluginConfig.id(plugin)}), job) do
      :gone -> throw({__MODULE__, :gone})
      answer -> answer
    end
  end

  defp ask(plugin, job) do
    Plugin.ask(plugin, job)
  catch
    # The process of the plugin broke, or was still to come.
    :exit, _reason -> :gone
  end

  # In the thread

  # If nobody applies entries there is nobody to wait for.
  defp replay(%{behind: {seen, steps}, kernel: kernel} = runtime) do
    if State.plugins(kernel, :apply_entry) == [],
      do: {:done, :replay, {:ok, Replay.without_plugins(seen, steps)}, runtime},
      else: {:ok, start_replay(runtime, seen, steps)}
  end

  defp start_replay(runtime, seen, steps) do
    %{runtime | group: %__MODULE__{job: :replay, by: Replay.start(workers(runtime), seen, steps)}}
  catch
    :exit, _reason -> wait(runtime, :replay, @soon)
  end

  defp wait(runtime, job, delay) do
    timer = :erlang.start_timer(delay, self(), __MODULE__)
    %{runtime | group: %__MODULE__{job: job, timer: timer}}
  end

  @doc """
  Has whatever goes on come to nothing. Only what somebody waits for isn't found again by
  itself, so that is put back.
  """
  @spec drop(Runtime.t()) :: Runtime.t()
  def drop(%Runtime{group: nil} = runtime), do: runtime

  def drop(%Runtime{group: %__MODULE__{job: job, by: by, timer: timer}} = runtime) do
    if timer, do: Process.cancel_timer(timer)
    :ok = leave(runtime, by)
    Runtime.advance(Runtime.put_back(%{runtime | group: nil}, job))
  end

  defp leave(_runtime, nil), do: :ok
  defp leave(_runtime, %Replay{} = replay), do: Replay.kill(replay)

  # It only runs code of the kernel. The callback it waits for is ended by its plugin.
  defp leave(_runtime, %Task{} = task) do
    _too_late = Task.shutdown(task, :brutal_kill)
    :ok
  end

  # The process of the Run has more to do.
  defp leave(runtime, {pid, _ref}), do: each_plugin(runtime, &Plugin.leave(&1, pid))

  @doc "Has whatever goes on, and waits for its next try, tried again now."
  @spec retry_now(Runtime.t()) :: Runtime.t()
  def retry_now(%Runtime{group: nil} = runtime), do: runtime
  def retry_now(%Runtime{group: %__MODULE__{by: nil}} = runtime), do: drop(runtime)

  def retry_now(%Runtime{} = runtime) do
    :ok = each_plugin(runtime, &Plugin.retry_now/1)
    runtime
  end

  defp each_plugin(runtime, fun) do
    line = Runtime.line(runtime)

    for plugin <- runtime.initial.config.plugins,
        do: :ok = fun.(Names.via({:plugin, line, PluginConfig.id(plugin)}))

    :ok
  end

  @doc "What a message says about what goes on."
  @spec news(Runtime.t(), message :: term()) :: news()
  def news(%Runtime{group: %__MODULE__{by: %Replay{} = replay} = group} = runtime, message) do
    case Replay.news(replay, message) do
      {:done, draft} -> {:done, :replay, {:ok, draft}, %{runtime | group: nil}}
      {:crash, crash} -> replay_broke(%{runtime | group: nil}, crash)
      :ended -> {:ok, wait(runtime, :replay, @soon)}
      {:goes_on, replay} -> {:ok, %{runtime | group: %{group | by: replay}}}
      :none -> :none
    end
  end

  def news(%Runtime{group: %__MODULE__{timer: timer}} = runtime, {:timeout, timer, __MODULE__}),
    do: {:ok, drop(runtime)}

  def news(%Runtime{group: %__MODULE__{by: %Task{ref: ref}}} = runtime, {ref, result}) do
    Process.demonitor(ref, [:flush])
    result(runtime, result)
  end

  def news(%Runtime{group: %__MODULE__{by: {_run, ref}}} = runtime, {ref, result}),
    do: result(runtime, result)

  # Somebody ended it, most likely its supervisor, maybe before it was monitored. Anything
  # else is a mistake in the kernel.
  def news(
        %Runtime{group: %__MODULE__{by: %Task{ref: ref}, job: job}} = runtime,
        {:DOWN, ref, :process, _pid, reason}
      ) do
    if reason in [:killed, :shutdown, :noproc],
      do: {:ok, wait(Runtime.put_back(runtime, job), :replay, @soon)},
      else: exit({:shifu_kernel, reason})
  end

  # The process of the Run is started again for the next job of it.
  def news(%Runtime{run: {pid, monitor}} = runtime, {:DOWN, monitor, :process, pid, _reason}) do
    runtime = %{runtime | run: nil}

    case runtime.group do
      %{by: {^pid, _ref}} -> {:ok, drop(%{runtime | group: %{runtime.group | by: nil}})}
      _nothing_of_it -> {:ok, runtime}
    end
  end

  def news(%Runtime{}, _message), do: :none

  defp result(%{group: %{job: job}} = runtime, :gone),
    do: {:ok, wait(Runtime.put_back(runtime, job), :replay, @soon)}

  defp result(%{group: %{job: job}} = runtime, {:done, result}),
    do: finish(%{runtime | group: nil}, job, result)

  defp finish(runtime, %{once?: false} = job, {{:crash, crash}, draft}) do
    case Runtime.give_up(runtime, crash) do
      {:without, runtime} -> {:ok, Runtime.advance(Runtime.put_back(runtime, job))}
      {:failed, runtime} -> {:done, job, {{:crash, crash}, draft}, runtime}
    end
  end

  defp finish(runtime, job, result), do: {:done, job, result, runtime}

  defp replay_broke(runtime, crash) do
    case Runtime.replay_broke(runtime, crash) do
      {:again, delay, runtime} -> {:ok, wait(runtime, :replay, delay)}
      {:over, runtime} -> {:done, :replay, {{:crash, crash}, nil}, runtime}
    end
  end
end
