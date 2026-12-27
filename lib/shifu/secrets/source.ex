defmodule Shifu.Secrets.Source do
  @moduledoc """
  Where the value of a secret or a variable comes from, such as a vault.

  A module with this behaviour is named in the options of `Shifu.Secrets` as
  `{module, key}`:

      defmodule MyApp.Vault do
        @behaviour Shifu.Secrets.Source

        @impl true
        def fetch(path), do: MyApp.VaultCache.read(path)
      end

  It is asked each time a value is used, and Shifu keeps none for later. So renewing
  and caching are up to the source, and so is when a new value counts.

  A named function of no arguments, such as `&MyApp.Tokens.slack/0`, is a source as
  well, and answers the same way.

  A source has 5 seconds. One that takes longer, raises or answers something else
  counts as `:unavailable`, and only the name of the secret is logged: a message of
  an exception may hold the value. A secret has to be a binary. An empty one counts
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

  # `:broken` is a source that raised or answered something else, to be logged.
  @typedoc false
  @type answer :: {:ok, term()} | {:error, :not_found | :unavailable | :broken}

  # In milliseconds, as for the check at the start.
  @limit 5_000

  @doc false
  # How a source is written in the options, and whether it may be missing. Only a
  # variable may be a value. Nothing of what is refused goes into the message.
  @spec parse!(:secret | :variable, String.t(), term()) :: {t(), optional? :: boolean()}
  def parse!(kind, name, {:env, variable, [optional: optional?]}) when is_binary(variable),
    do: {{:env, variable}, boolean!(kind, name, optional?)}

  def parse!(_kind, _name, {:env, variable}) when is_binary(variable),
    do: {{:env, variable}, false}

  def parse!(kind, name, {module, key, [optional: optional?]}) when is_atom(module),
    do: {module!(kind, name, module, key), boolean!(kind, name, optional?)}

  def parse!(kind, name, {function, [optional: optional?]}) when is_function(function),
    do: {function!(kind, name, function), boolean!(kind, name, optional?)}

  def parse!(kind, name, {module, key}) when is_atom(module),
    do: {module!(kind, name, module, key), false}

  def parse!(kind, name, function) when is_function(function),
    do: {function!(kind, name, function), false}

  def parse!(:variable, _name, value), do: {{:value, value}, false}
  def parse!(kind, name, _other), do: refuse(kind, name, "isn't one")

  defp module!(kind, name, module, key) do
    if Code.ensure_loaded?(module) and function_exported?(module, :fetch, 1),
      do: {:module, module, key},
      else: refuse(kind, name, "names a module without fetch/1")
  end

  # An anonymous function can't be stored.
  defp function!(kind, name, function) do
    info = Function.info(function)

    if info[:type] == :external and info[:arity] == 0,
      do: {:function, function},
      else: refuse(kind, name, "has to be a named function without arguments, &Module.name/0")
  end

  defp boolean!(_kind, _name, optional?) when is_boolean(optional?), do: optional?
  defp boolean!(kind, name, _other), do: refuse(kind, name, "has an :optional that is no boolean")

  @spec refuse(:secret | :variable, String.t(), String.t()) :: no_return()
  defp refuse(kind, name, what),
    do: raise(ArgumentError, "the source of the #{kind} #{inspect(name)} #{what}")

  @doc false
  # In a task, so that it can be given up. Exits are trapped meanwhile: whatever the
  # source links to would take the caller down with a reason that may hold the value.
  @spec read(:secret | :variable, t()) :: answer()
  def read(kind, source) do
    trapped = Process.flag(:trap_exit, true)
    task = Task.async(fn -> ask(kind, source) end)

    answer =
      case Task.yield(task, @limit) || Task.shutdown(task, :brutal_kill) do
        {:ok, answer} -> answer
        nil -> {:error, :unavailable}
        {:exit, _reason} -> {:error, :broken}
      end

    Process.flag(:trap_exit, trapped)
    answer
  end

  defp ask(kind, source) do
    case value(source) do
      {:ok, ""} -> {:error, :not_found}
      {:ok, value} when kind == :variable or is_binary(value) -> {:ok, value}
      {:error, reason} when reason in [:not_found, :unavailable] -> {:error, reason}
      _other -> {:error, :broken}
    end
  catch
    _kind, _reason -> {:error, :broken}
  end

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
