defmodule Shifu.Kernel.Crash do
  @moduledoc """
  Tells why code broke without telling what it worked on.

  A stacktrace may hold the arguments of a function: the Session, an entry, or a
  result that a plugin would never have let pass. Only their number is kept.

  The message of an exception stays as it is, whoever raises it decides about
  that.
  """

  @doc """
  Runs a function in a process that works on what a log mustn't show. If it breaks,
  the stacktrace, which goes to the log and to whoever waits for an answer, has
  numbers in place of arguments.
  """
  @spec private((-> result)) :: result when result: term()
  def private(fun) do
    fun.()
  catch
    kind, reason -> :erlang.raise(kind, reason, without_args(__STACKTRACE__))
  end

  @doc "The reason of an exit, or an exception, in a line for the Tape and a model."
  @spec text(:error | :exit | :throw, term(), Exception.stacktrace()) :: String.t()
  def text(kind, reason, stacktrace \\ [])
  def text(:exit, reason, _stacktrace), do: exit_text(reason)
  def text(kind, reason, stacktrace), do: Exception.format_banner(kind, reason, stacktrace)

  defp exit_text({reason, {module, function, args}}) when is_atom(module) and is_list(args) do
    "exited in #{Exception.format_mfa(module, function, length(args))}: #{exit_text(reason)}"
  end

  # What a crash looks like to those who are linked to the process.
  defp exit_text({error, stacktrace}) when is_exception(error) and is_list(stacktrace),
    do: Exception.format_banner(:error, error)

  defp exit_text({reason, [{module, _function, _args, _location} | _callers] = stacktrace})
       when is_atom(module),
       do: Exception.format_banner(:error, reason, stacktrace)

  defp exit_text(reason), do: Exception.format_exit(reason)

  @doc "A stacktrace, or the reason of an exit, with numbers in place of arguments."
  @spec without_args(term()) :: term()
  def without_args([{module, _function, _args, _location} | _callers] = stacktrace)
      when is_atom(module),
      do: Enum.map(stacktrace, &number/1)

  # Why a supervisor couldn't start a process.
  def without_args({:EXIT, reason}), do: {:EXIT, without_args(reason)}

  def without_args({:failed_to_start_child, id, reason}),
    do: {:failed_to_start_child, id, without_args(reason)}

  def without_args({reason, {module, function, args}}) when is_atom(module) and is_list(args),
    do: {without_args(reason), {module, function, length(args)}}

  def without_args({reason, [_call | _callers] = stacktrace}),
    do: {without_args(reason), without_args(stacktrace)}

  def without_args({:shutdown, reason}), do: {:shutdown, without_args(reason)}

  def without_args(other), do: other

  defp number({module, function, args, location}) when is_list(args),
    do: {module, function, length(args), location}

  defp number(call), do: call
end
