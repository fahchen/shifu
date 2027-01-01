defmodule Shifu.Kernel.Crash do
  @moduledoc """
  Tells why code broke without telling what it worked on.

  A stacktrace may hold the arguments of a function: the Session, an entry, or a
  result that a plugin would never have let pass. Only their number is kept.

  The message of an exception stays as it is, whoever raises it decides about
  that.
  """

  # A list that is improper has no length, which fails the guard.
  defguardp is_arity(args) when args in 0..255 or length(args) in 0..255

  defguardp is_function_call(module, function, args)
            when is_atom(module) and is_atom(function) and is_arity(args)

  @doc """
  Runs a function in a process that works on what a log mustn't show. If it breaks,
  the stacktrace, which goes to the log and to whoever waits for an answer, has
  numbers in place of arguments.
  """
  @spec private((-> result)) :: result when result: term()
  def private(fun) do
    fun.()
  catch
    kind, reason -> :erlang.raise(kind, reason, calls(__STACKTRACE__))
  end

  @doc """
  What has ended something, in a line for the Tape, a log and a model: the message of an
  exception, and what `shown/1` leaves of anything else.
  """
  @spec text(:error | :exit | :throw, term(), Exception.stacktrace()) :: String.t()
  def text(kind, reason, stacktrace \\ [])
  def text(:exit, reason, _stacktrace), do: exit_text(reason)
  def text(:throw, value, _stacktrace), do: "** (throw) " <> shown(value)

  def text(:error, reason, stacktrace) do
    case Exception.normalize(:error, reason, Enum.filter(stacktrace, &call?/1)) do
      # No message that anybody wrote, only the value.
      %ErlangError{original: original} -> "** (ErlangError) " <> shown(original)
      error -> Exception.format_banner(:error, error)
    end
  end

  defp exit_text({error, []}) when is_exception(error), do: text(:error, error)

  defp exit_text({reason, {module, function, args}})
       when is_function_call(module, function, args) do
    "exited in #{Exception.format_mfa(module, function, arity(args))}: #{exit_text(reason)}"
  end

  defp exit_text({:shutdown, reason}), do: "shutdown: " <> exit_text(reason)
  defp exit_text({:EXIT, reason}), do: exit_text(reason)

  defp exit_text({:failed_to_start_child, id, reason}),
    do: "failed to start child: #{shown(id)}: #{exit_text(reason)}"

  # What a crash looks like to those who are linked to the process.
  defp exit_text({reason, calls} = pair),
    do: if(stacktrace?(calls), do: text(:error, reason, calls), else: shown_parts(pair))

  defp exit_text(reason) when is_atom(reason), do: Exception.format_exit(reason)
  defp exit_text(reason), do: shown(reason)

  @doc """
  A term as far as it says what is wrong: its names, which are atoms, and the messages of
  exceptions. Anything else may be a value that nobody should see, and is `...`.
  """
  @spec shown(term()) :: String.t()
  def shown(error) when is_exception(error), do: text(:error, error)

  # The storage names an entry by where it is on the Tape.
  def shown({:corrupt, {line, number} = position}) when is_binary(line) and is_integer(number),
    do: inspect({:corrupt, position})

  def shown({:unknown_version, {line, number}, version} = reason)
      when is_binary(line) and is_integer(number) and is_integer(version),
      do: inspect(reason)

  def shown({:exit, reason}), do: "{:exit, #{exit_text(reason)}}"

  def shown(tuple) when is_tuple(tuple),
    do: if(stacktrace(tuple) == [], do: shown_parts(tuple), else: exit_text(tuple))

  def shown(name) when is_atom(name) or is_pid(name), do: inspect(name)
  def shown(_value), do: "..."

  defp shown_parts(tuple),
    do: "{#{tuple |> Tuple.to_list() |> Enum.map_join(", ", &shown/1)}}"

  @doc "The stacktrace in the reason of an exit, without arguments, or an empty one."
  @spec stacktrace(term()) :: Exception.stacktrace()
  def stacktrace({kind, reason}) when kind in [:exit, :shutdown, :EXIT], do: stacktrace(reason)
  def stacktrace({:failed_to_start_child, _id, reason}), do: stacktrace(reason)

  def stacktrace({reason, {module, function, args}})
      when is_function_call(module, function, args),
      do: stacktrace(reason)

  def stacktrace({_reason, calls}), do: if(stacktrace?(calls), do: calls(calls), else: [])
  def stacktrace(_other), do: []

  @doc """
  The calls of a stacktrace that Erlang gives, with numbers in place of arguments. Code can
  raise with one that it has made up, so what is no call is left out.
  """
  @spec calls(Exception.stacktrace()) :: Exception.stacktrace()
  def calls(stacktrace), do: for(call <- stacktrace, call?(call), do: number(call))

  @doc "The reason of an exit, with numbers in place of arguments."
  @spec without_args(term()) :: term()
  # Why a supervisor couldn't start a process.
  def without_args({:EXIT, reason}), do: {:EXIT, without_args(reason)}

  def without_args({:failed_to_start_child, id, reason}),
    do: {:failed_to_start_child, id, without_args(reason)}

  def without_args({:shutdown, reason}), do: {:shutdown, without_args(reason)}

  def without_args({reason, {module, function, args}})
      when is_function_call(module, function, args),
      do: {without_args(reason), {module, function, arity(args)}}

  def without_args({reason, calls} = pair),
    do: if(stacktrace?(calls), do: {without_args(reason), calls(calls)}, else: pair)

  def without_args(other), do: other

  # Ordinary data may look like a stacktrace at first sight. To take it for one shows it, or
  # breaks whoever formats it.
  defp stacktrace?([_call | _callers] = list),
    do: not List.improper?(list) and Enum.all?(list, &call?/1)

  defp stacktrace?(_other), do: false

  defp call?({module, function, args, location})
       when is_function_call(module, function, args),
       do: location?(location)

  defp call?({fun, args, location}) when is_function(fun) and is_arity(args),
    do: location?(location)

  defp call?(_other), do: false

  defp location?(location) do
    Keyword.keyword?(location) and :io_lib.char_list(Keyword.get(location, :file, [])) and
      is_integer(Keyword.get(location, :line, 0))
  end

  defp number({module, function, args, location}), do: {module, function, arity(args), location}
  defp number({fun, args, location}), do: {fun, arity(args), location}

  defp arity(args) when is_list(args), do: length(args)
  defp arity(arity), do: arity
end
