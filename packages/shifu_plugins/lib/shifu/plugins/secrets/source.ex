defmodule Shifu.Plugins.Secrets.Source do
  @moduledoc """
  Where the value of a secret or a variable comes from, such as a vault.

  A module with this behaviour is named in the options of `Shifu.Plugins.Secrets` as
  `{module, key}`:

      defmodule MyApp.Vault do
        @behaviour Shifu.Plugins.Secrets.Source

        @impl true
        def fetch(path), do: MyApp.VaultCache.read(path)
      end

  It is asked each time a value is used, and Shifu keeps none for later. So renewing
  and caching are up to the source, and so is when a new value counts.

  A named function of no arguments, such as `&MyApp.Tokens.slack/0`, is a source as
  well, and answers the same way.

  A source has 5 seconds by default, configurable with `:source_timeout` in `Shifu.Plugins.Secrets`. One that takes longer, raises or answers something else
  counts as `:unavailable`, and only the name of the secret and the kind of error are
  logged, such as `RuntimeError`: a message of an exception may hold the value. When
  the plugin starts, a function that doesn't exist is an error, since waiting won't
  help. A secret has to be a binary. An empty one counts
  as `:not_found`, since it can't be taken out of anything.
  """

  @doc "The value for `key`, the second element of `{module, key}`."
  @callback fetch(key :: term()) :: {:ok, term()} | {:error, :not_found | :unavailable}

  @typedoc "A source as the plugin keeps it."
  @type t ::
          {:env, String.t()}
          | {:module, module(), term()}
          | {:function, (-> term())}
          | {:value, term()}

  # `:broken` is a source that raised or answered something else, `:undefined` one that
  # calls a function that isn't there. What they say is for the log and holds no value.
  @typedoc false
  @type answer ::
          {:ok, term()}
          | {:error, :not_found | :unavailable | {:broken | :undefined, String.t()}}

  # How often it is looked at whether whoever asked is still there.
  @tick 50

  @doc false
  # The sources by name, from how they are written in the options, and whether each may be
  # missing. Only a variable may be a value. Nothing of what is refused goes into the message.
  @spec parse(term(), :secret | :variable) ::
          {:ok, %{optional(String.t()) => {t(), optional? :: boolean()}}} | {:error, String.t()}
  def parse(%{} = named, kind) do
    Enum.reduce_while(named, {:ok, %{}}, fn {name, written}, {:ok, done} ->
      case source(kind, name, written) do
        {:ok, source} -> {:cont, {:ok, Map.put(done, name, source)}}
        error -> {:halt, error}
      end
    end)
  end

  def parse(_other, _kind), do: {:error, "expected a map of names and sources"}

  defp source(kind, name, _written) when not is_binary(name),
    do: {:error, "the name of a #{kind} has to be a string"}

  defp source(kind, name, {:env, variable, [optional: optional?]}) when is_binary(variable),
    do: optional(kind, name, {:env, variable}, optional?)

  defp source(_kind, _name, {:env, variable}) when is_binary(variable),
    do: {:ok, {{:env, variable}, false}}

  defp source(kind, name, {module, key, [optional: optional?]}) when is_atom(module) do
    with {:ok, source} <- module(kind, name, module, key),
         do: optional(kind, name, source, optional?)
  end

  defp source(kind, name, {function, [optional: optional?]}) when is_function(function) do
    with {:ok, source} <- function(kind, name, function),
         do: optional(kind, name, source, optional?)
  end

  defp source(kind, name, {module, key}) when is_atom(module),
    do: source(kind, name, {module, key, [optional: false]})

  defp source(kind, name, function) when is_function(function),
    do: source(kind, name, {function, [optional: false]})

  defp source(:variable, _name, value), do: {:ok, {{:value, value}, false}}
  defp source(kind, name, _other), do: refuse(kind, name, "isn't one")

  defp module(kind, name, module, key) do
    if Code.ensure_loaded?(module) and function_exported?(module, :fetch, 1),
      do: {:ok, {:module, module, key}},
      else: refuse(kind, name, "names a module without fetch/1")
  end

  # An anonymous function can't be stored.
  defp function(kind, name, function) do
    info = Function.info(function)

    if info[:type] == :external and info[:arity] == 0,
      do: {:ok, {:function, function}},
      else: refuse(kind, name, "has to be a named function without arguments, &Module.name/0")
  end

  defp optional(_kind, _name, source, optional?) when is_boolean(optional?),
    do: {:ok, {source, optional?}}

  defp optional(kind, name, _source, _other),
    do: refuse(kind, name, "has an :optional that is no boolean")

  defp refuse(kind, name, what),
    do: {:error, "the source of the #{kind} #{inspect(name)} #{what}"}

  @doc false
  # The source runs in a task of its own, so that it can be given up. Whatever it
  # links to would take its caller down with a reason that may hold the value, so a
  # process in between traps that. It ends soon after its caller does, so it holds up
  # neither a stop nor the close of a Session.
  @spec read(:secret | :variable, t(), pos_integer()) :: answer()
  def read(kind, source, timeout) do
    caller = self()
    Task.await(Task.async(fn -> guard(kind, source, caller, timeout) end), :infinity)
  end

  defp guard(kind, source, caller, timeout) do
    Process.flag(:trap_exit, true)
    deadline = System.monotonic_time(:millisecond) + timeout
    wait(Task.async(fn -> ask(kind, source) end), caller, deadline)
  end

  # By the clock: waits that are counted add up to more than the limit on a busy node.
  defp wait(task, caller, deadline) do
    case Task.yield(task, min(@tick, max(0, deadline - System.monotonic_time(:millisecond)))) do
      {:ok, answer} ->
        answer

      # Something it was linked to took it down.
      {:exit, _reason} ->
        {:error, {:broken, "exit"}}

      nil ->
        if Process.alive?(caller) and System.monotonic_time(:millisecond) < deadline,
          do: wait(task, caller, deadline),
          else: give_up(task)
    end
  end

  defp give_up(task) do
    _too_late = Task.shutdown(task, :brutal_kill)
    {:error, :unavailable}
  end

  defp ask(kind, source) do
    case value(source) do
      {:ok, ""} -> {:error, :not_found}
      {:ok, value} when kind == :variable or is_binary(value) -> {:ok, value}
      {:error, reason} when reason in [:not_found, :unavailable] -> {:error, reason}
      _other -> {:error, {:broken, "an answer it can't have"}}
    end
  catch
    :error, reason -> {:error, error(Exception.normalize(:error, reason, __STACKTRACE__))}
    kind, _reason -> {:error, {:broken, Atom.to_string(kind)}}
  end

  defp error(%UndefinedFunctionError{module: module, function: function, arity: arity}),
    do: {:undefined, "#{inspect(module)}.#{function}/#{arity} is undefined"}

  defp error(%error{}), do: {:broken, inspect(error)}

  defp value({:env, name}) do
    case System.get_env(name) do
      nil -> {:error, :not_found}
      value -> {:ok, value}
    end
  end

  defp value({:module, module, key}), do: module.fetch(key)
  defp value({:function, function}), do: function.()
  defp value({:value, value}), do: {:ok, value}
end
