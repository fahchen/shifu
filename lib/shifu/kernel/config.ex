defmodule Shifu.Kernel.Config do
  @moduledoc """
  The plugins and executors of one Session, checked.

  Executors come from the application and from the plugins. The application's
  win. Two plugins that bring the same name are an error, unless the
  application registers it.

  `drop_on_stop` has the names of the executors that give up their results to a
  stop, see `c:Shifu.Executor.drop_on_stop?/0`.
  """

  alias Shifu.Executor
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Plugin
  alias Shifu.PluginCrash

  defstruct plugins: [], executors: %{}, drop_on_stop: []

  @type t :: %__MODULE__{
          plugins: [PluginConfig.t()],
          executors: %{optional(String.t()) => {module(), keyword()}},
          drop_on_stop: [String.t()]
        }

  @type error ::
          {:not_a_plugin, term()}
          | {:duplicate_plugin, module()}
          | {:invalid_on_crash, module(), term()}
          | {:cannot_skip, module()}
          | {:not_an_executor, term(), term()}
          | {:duplicate_executor, String.t(), [module()]}
          | PluginCrash.t()

  @required [init_session: 2, next_step: 1, before_append: 2, apply_entry: 2]

  @doc "Checks the configuration of a Session."
  @spec new([Plugin.spec()], %{optional(String.t()) => Executor.spec()}) ::
          {:ok, t()} | {:error, error()}
  def new(plugins, executors \\ %{}) do
    with {:ok, plugins} <- map_ok(plugins, &plugin/1),
         :ok <- unique(plugins),
         {:ok, own} <- map_ok(executors, &executor/1),
         {:ok, brought} <- map_ok(plugins, &brought/1),
         {:ok, brought} <- merge(List.flatten(brought), Map.new(own)) do
      executors = Map.merge(brought, Map.new(own))
      drop = for {name, {module, _opts}} <- executors, drops?(module), do: name
      {:ok, %__MODULE__{plugins: plugins, executors: executors, drop_on_stop: drop}}
    end
  end

  defp drops?(module),
    do: function_exported?(module, :drop_on_stop?, 0) and module.drop_on_stop?()

  defp plugin({module, opts}) when is_atom(module) and is_list(opts) do
    {on_crash, opts} = Keyword.pop(opts, :on_crash, :stop)

    cond do
      not implements?(module, @required) -> {:error, {:not_a_plugin, module}}
      on_crash not in [:stop, :skip] -> {:error, {:invalid_on_crash, module, on_crash}}
      on_crash == :skip and not skippable?(module) -> {:error, {:cannot_skip, module}}
      true -> {:ok, %PluginConfig{module: module, opts: opts, on_crash: on_crash}}
    end
  end

  defp plugin(module) when is_atom(module), do: plugin({module, []})
  defp plugin(other), do: {:error, {:not_a_plugin, other}}

  # What skipping a plugin may not cost: entries nobody checked. The other half,
  # a plugin that writes assigns, only shows once it does.
  defp skippable?(module), do: not Plugin.checks_entries?(module)

  defp unique(plugins) do
    modules = Enum.map(plugins, & &1.module)

    case modules -- Enum.uniq(modules) do
      [] -> :ok
      [module | _more] -> {:error, {:duplicate_plugin, module}}
    end
  end

  defp brought(plugin) do
    if function_exported?(plugin.module, :executors, 1) do
      with {:ok, executors} <- call_executors(plugin),
           {:ok, executors} <- map_ok(executors, &executor/1) do
        {:ok, Enum.map(executors, fn {name, spec} -> {name, spec, plugin.module} end)}
      end
    else
      {:ok, []}
    end
  end

  defp call_executors(plugin) do
    case PluginConfig.call(plugin, :executors, [plugin.opts]) do
      {:ok, executors} when is_map(executors) -> {:ok, executors}
      {:ok, other} -> {:error, {:not_an_executor, plugin.module, other}}
      {:crash, crash} -> {:error, crash}
    end
  end

  defp merge(brought, own) do
    by_name =
      brought
      |> Enum.group_by(fn {name, _spec, _plugin} -> name end)
      |> Map.drop(Map.keys(own))

    with {:ok, executors} <- map_ok(by_name, &only_one/1), do: {:ok, Map.new(executors)}
  end

  defp only_one({name, [{name, spec, _plugin}]}), do: {:ok, {name, spec}}

  defp only_one({name, several}),
    do: {:error, {:duplicate_executor, name, Enum.map(several, &elem(&1, 2))}}

  defp executor({name, {module, opts}})
       when is_binary(name) and is_atom(module) and is_list(opts) do
    if implements?(module, run: 2),
      do: {:ok, {name, {module, opts}}},
      else: {:error, {:not_an_executor, name, module}}
  end

  defp executor({name, module}) when is_atom(module), do: executor({name, {module, []}})
  defp executor({name, other}), do: {:error, {:not_an_executor, name, other}}

  defp implements?(module, functions) do
    Code.ensure_loaded?(module) and
      Enum.all?(functions, fn {name, arity} -> function_exported?(module, name, arity) end)
  end

  # Maps as long as the function answers {:ok, value}.
  defp map_ok(items, fun) do
    result =
      Enum.reduce_while(items, [], fn item, done ->
        case fun.(item) do
          {:ok, value} -> {:cont, [value | done]}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    if is_list(result), do: {:ok, Enum.reverse(result)}, else: result
  end
end
