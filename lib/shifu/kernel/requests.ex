defmodule Shifu.Kernel.Requests do
  @moduledoc """
  What the agent has asked the `Shifu.Kernel.TapeWriter` and not heard back, and
  how long that may take.

  When the time is over the writer is killed, and its supervisor starts another
  one. Each time counts as a restart, and too many of them end the Session: more
  than 3 in 5 seconds. So after a kill that follows another one within that time,
  there is a pause before the next request.
  """

  use TypedStructor

  alias Shifu.Kernel.Names
  alias Shifu.Kernel.TapeWriter

  # The supervisor counts in whole seconds, both ends included: with this pause the
  # fourth kill comes more than 5 of them after the first.
  @recent 5_000
  @pause 3_000

  typed_structor do
    @typedoc """
      * `asked` - what isn't answered, each with a label
      * `timer` - of what the writer works on
      * `writer` - the process that does that
      * `expired?` - it was killed for taking too long, and nothing is at work since
      * `killed_at` - when that last happened, in monotonic milliseconds
      * `resume_at` - nothing is asked before that
    """

    field :session_id, String.t(), enforce: true
    field :timeout, timeout(), enforce: true
    field :asked, :gen_server.request_id_collection(), enforce: true
    field :timer, reference()
    field :writer, pid()
    field :expired?, boolean(), default: false
    field :killed_at, integer()
    field :resume_at, integer()
  end

  @doc """
  Nothing is asked yet. A writer that is busy with what an agent before this one
  asked has the same time for that.
  """
  @spec new(String.t(), timeout()) :: t()
  def new(session_id, timeout) do
    requests = %__MODULE__{
      session_id: session_id,
      timeout: timeout,
      asked: :gen_server.reqids_new()
    }

    case Names.lookup({:tape_writer, session_id}) do
      {writer, :busy} -> at_work(requests, writer)
      _idle_or_missing -> requests
    end
  end

  @doc "Sends a request. A writer that is missing answers with an error by itself."
  @spec ask(t(), TapeWriter.request(), term()) :: t()
  def ask(%__MODULE__{} = requests, request, label) do
    writer = Names.via({:tape_writer, requests.session_id})
    %{requests | asked: :gen_server.send_request(writer, request, label, requests.asked)}
  end

  @doc "The writer starts on something, so its time runs from now."
  @spec at_work(t(), pid()) :: t()
  def at_work(%__MODULE__{} = requests, writer) do
    requests = stop_timer(requests)
    %{requests | writer: writer, expired?: false, timer: timer(requests.timeout)}
  end

  @doc "Kills the writer if this timer is the one that runs."
  @spec expired(t(), reference()) :: t()
  def expired(%__MODULE__{timer: timer} = requests, timer) do
    Process.exit(requests.writer, :kill)
    now = now()
    recent? = requests.killed_at != nil and now - requests.killed_at < @recent
    resume_at = if recent?, do: now + @pause, else: now
    %{requests | timer: nil, expired?: true, killed_at: now, resume_at: resume_at}
  end

  def expired(%__MODULE__{} = requests, _earlier), do: requests

  @doc "Milliseconds to wait before the next request."
  @spec pause(t()) :: non_neg_integer()
  def pause(%__MODULE__{resume_at: nil}), do: 0
  def pause(%__MODULE__{resume_at: resume_at}), do: max(resume_at - now(), 0)

  @doc """
  Whether the message answers a request. `{:error, reason}` is the answer for a
  writer that is gone.
  """
  @spec answer(t(), message :: term()) :: {:ok, label :: term(), answer :: term(), t()} | :none
  def answer(%__MODULE__{} = requests, message) do
    case :gen_server.check_response(message, requests.asked, true) do
      {response, label, asked} ->
        {:ok, label, read(requests, response), stop_timer(%{requests | asked: asked})}

      _not_an_answer ->
        :none
    end
  end

  defp read(_requests, {:reply, answer}), do: answer
  defp read(%{expired?: true}, {:error, _killed}), do: {:error, :timeout}
  defp read(_requests, {:error, {reason, _writer}}), do: {:error, reason}

  defp timer(:infinity), do: nil
  defp timer(timeout), do: :erlang.start_timer(timeout, self(), __MODULE__)

  defp stop_timer(%{timer: nil} = requests), do: requests

  defp stop_timer(requests) do
    _left = :erlang.cancel_timer(requests.timer)
    %{requests | timer: nil}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
