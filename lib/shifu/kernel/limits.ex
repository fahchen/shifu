defmodule Shifu.Kernel.Limits do
  @moduledoc """
  How long the `Shifu.Kernel.TapeWriter` may take for what it works on, whoever
  asked for it. The agent alone ends one that takes too long, and its supervisor
  starts another one.

  Each time counts as a restart, and too many of them end the Session: more than 3
  in 5 seconds. So after a kill that follows another one within that time, there is
  a pause before the next request.
  """

  use TypedStructor

  alias Shifu.Kernel.Names

  # The supervisor counts in whole seconds, both ends included: with this pause the
  # fourth kill comes more than 5 of them after the first.
  @recent 5_000
  @pause 3_000

  typed_structor do
    @typedoc """
      * `timer` - of what the writer works on
      * `writer` - the process that does that
      * `expired?` - it was killed for taking too long, and nothing is at work since
      * `killed_at` - when that last happened, in monotonic milliseconds
      * `resume_at` - nothing is asked before that
    """

    field :timeout, timeout(), enforce: true
    field :timer, reference()
    field :writer, pid()
    field :expired?, boolean(), default: false
    field :killed_at, integer()
    field :resume_at, integer()
  end

  @doc """
  A writer that is busy with what was asked before this agent started has the
  same time for that.
  """
  @spec new(String.t(), timeout()) :: t()
  def new(session_id, timeout) do
    limits = %__MODULE__{timeout: timeout}

    case Names.lookup({:tape_writer, session_id}) do
      {writer, :busy} -> at_work(limits, writer)
      _idle_or_missing -> limits
    end
  end

  @doc "The writer starts on something, so its time runs from now."
  @spec at_work(t(), pid()) :: t()
  def at_work(%__MODULE__{} = limits, writer) do
    limits = stop_timer(limits)
    %{limits | writer: writer, expired?: false, timer: timer(limits.timeout)}
  end

  @doc "The writer is done."
  @spec idle(t()) :: t()
  def idle(%__MODULE__{} = limits), do: stop_timer(limits)

  @doc "Kills the writer if this timer is the one that runs."
  @spec expired(t(), reference()) :: t()
  def expired(%__MODULE__{timer: timer} = limits, timer) do
    if Process.alive?(limits.writer), do: kill(limits), else: %{limits | timer: nil}
  end

  def expired(%__MODULE__{} = limits, _earlier), do: limits

  @doc "Milliseconds to wait before the next request."
  @spec pause(t()) :: non_neg_integer()
  def pause(%__MODULE__{resume_at: nil}), do: 0
  def pause(%__MODULE__{resume_at: resume_at}), do: max(resume_at - now(), 0)

  defp kill(limits) do
    Process.exit(limits.writer, :kill)
    now = now()
    recent? = limits.killed_at != nil and now - limits.killed_at < @recent
    resume_at = if recent?, do: now + @pause, else: now
    %{limits | timer: nil, expired?: true, killed_at: now, resume_at: resume_at}
  end

  defp timer(:infinity), do: nil
  defp timer(timeout), do: :erlang.start_timer(timeout, self(), __MODULE__)

  defp stop_timer(%{timer: nil} = limits), do: limits

  defp stop_timer(limits) do
    _left = :erlang.cancel_timer(limits.timer)
    %{limits | timer: nil}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
