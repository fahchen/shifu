defmodule Shifu.Kernel.ToolCall do
  @moduledoc """
  What runs in the task of a call: the function of the tool, and the check of what it
  returns.

  If the function breaks, that is the result, and what it was linked to is ended, as the end
  of a process of its own would. The stacktrace goes to the log, with numbers in place of
  arguments. So nothing leaves the task that would have it logged with them.
  """

  require Logger

  import Shifu.Entry, only: [is_from: 1]

  alias Shifu.Entry
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Execution
  alias Shifu.Kernel.Schema
  alias Shifu.Tool.Context

  @doc """
  The execution of a call. `about` has the fields of its context but `emit`, and `failures` is
  how often it has failed before.
  """
  @spec job(Config.tool(), args :: term(), about :: map(), non_neg_integer()) :: Execution.job()
  def job({tool, _input, output}, args, about, failures) do
    %{run: run, name: name} = tool

    tool
    |> Map.take([:timeout, :max_retries, :retry_delay, :max_retry_delay, :resend])
    |> Map.merge(%{
      failures: failures,
      id: about.call_id,
      run: fn try ->
        context = struct!(Context, Map.put(about, :emit, &emit(about, try, &1)))
        run(fn -> args |> run.(context) |> added(name) |> result(output) end, context)
      end
    })
  end

  # A call and not a cast, so that a tool goes no faster than the thread. What piles up
  # there would keep a stop waiting, and take up memory without end.
  defp emit(about, try, piece) do
    GenServer.call(about.thread, {:output, about.call_id, try, piece}, :infinity)
  catch
    # The thread is restarting, or even its names are gone, because Shifu has stopped.
    # Such a piece is lost, and what sends it goes on.
    _kind, _reason -> :ok
  end

  defp run(fun, context) do
    own = linked()

    try do
      fun.()
    catch
      kind, reason ->
        text = Crash.text(kind, reason, __STACKTRACE__)
        trace = Crash.without_args(__STACKTRACE__)

        Logger.error(
          "the call #{inspect(context.call_id)} of #{context.session_id} broke: #{text}\n" <>
            Exception.format_stacktrace(trace)
        )

        end_all(linked() -- own, exit_reason(kind, reason, trace))
        {:error, {:exit, text}, []}
    end
  end

  # Before the function runs that is its supervisor.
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

  # What the function returned

  # A rewind is a success of its own kind, see `Shifu.Kernel.ModelRewind`.
  defp added({:rewind, to, text}, _tool)
       when (is_from(to) or to == :last_input) and is_binary(text),
       do: {:ok, nil, {:rewind, to, text}}

  defp added(:ok, _tool), do: {:ok, nil, []}
  defp added({kind, value}, _tool), do: {kind, value, []}
  defp added({kind, value, assigns: assigns}, _tool) when assigns == %{}, do: {kind, value, []}

  defp added({kind, value, assigns: assigns}, tool) when is_map(assigns),
    do: {kind, value, [put_in(Entry.assigns_changed(assigns).data.by, tool)]}

  defp added(other, _tool), do: {:invalid, other}

  # Here, because it may take a while.
  defp result({:ok, _none, {:rewind, _to, _text}} = result, _output), do: result

  defp result({:ok, value, _added} = result, output) do
    case Schema.check_output(output, value) do
      :ok -> result
      {:error, errors} -> invalid_output(errors, value)
    end
  end

  defp result({kind, _reason, _added} = result, _output) when kind in [:error, :unknown],
    do: result

  defp result({:invalid, returned}, _output), do: none_of_these(returned)
  defp result({kind, value, _added}, _output), do: none_of_these({kind, value})

  defp none_of_these(returned) do
    message =
      "run has to return :ok, {:ok, value}, {:error, reason} or {:unknown, reason}, " <>
        "the last three maybe with assigns: %{...} as a third element"

    invalid_output([message], returned)
  end

  # The work is done, so what came of it must not be lost: a receipt, for instance.
  defp invalid_output(errors, returned), do: {:error, {:invalid_output, errors, returned}, []}
end
