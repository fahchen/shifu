defmodule Shifu.Kernel.Config do
  @moduledoc """
  The plugins and tools of one Session, checked.

    * `plugins` - in the order they are asked
    * `tools` - by name, with the schema ready to check arguments
    * `drop_on_stop` - the tools that give up their results to a stop
  """

  alias Shifu.Kernel.PluginConfig
  alias Shifu.Plugin
  alias Shifu.PluginCrash
  alias Shifu.Tool

  defstruct plugins: [], tools: %{}, drop_on_stop: []

  @typedoc "A tool and its schema, `nil` if it has none."
  @type tool :: {Tool.t(), JSV.Root.t() | nil}

  @type t :: %__MODULE__{
          plugins: [PluginConfig.t()],
          tools: %{optional(String.t()) => tool()},
          drop_on_stop: [String.t()]
        }

  @type error ::
          {:not_a_plugin, term()}
          | {:duplicate_plugin, module()}
          | {:invalid_option, module(), {atom(), term()}}
          | {:invalid_tool, module(), term()}
          | {:duplicate_tool, String.t(), [module()]}
          | {:no_such_tool, String.t(), module()}
          | PluginCrash.t()

  @doc "Checks how the plugins are configured. They have no tools yet."
  @spec new([Plugin.spec()]) :: {:ok, t()} | {:error, error()}
  def new(plugins) do
    with {:ok, plugins} <- map_ok(plugins, &plugin/1),
         :ok <- unique(plugins),
         do: {:ok, %__MODULE__{plugins: plugins}}
  end

  @doc """
  Adds the tools that plugins bring.

  If several have the same name, `choice` says whose it is.
  """
  @spec with_tools(t(), [{module(), [term()]}], %{optional(String.t()) => module()}) ::
          {:ok, t()} | {:error, error()}
  def with_tools(%__MODULE__{} = config, brought, choice) do
    all = for {module, tools} <- brought, tool <- tools, do: {module, tool}

    with {:ok, tools} <- map_ok(all, &tool/1),
         by_name = Enum.group_by(tools, fn {name, _module, _tool} -> name end),
         :ok <- chosen(by_name, choice),
         {:ok, tools} <- map_ok(by_name, &only_one(&1, choice)) do
      drop = for {name, {%Tool{drop_on_stop: true}, _root}} <- tools, do: name
      {:ok, %{config | tools: Map.new(tools), drop_on_stop: drop}}
    end
  end

  defp plugin({module, opts}) when is_atom(module) and is_list(opts) do
    {own, opts} = Keyword.split(opts, [:on_crash, :timeout])
    plugin = struct!(%PluginConfig{module: module, opts: opts}, own)

    cond do
      not implements?(module) -> {:error, {:not_a_plugin, module}}
      plugin.on_crash not in [:stop, :skip] -> invalid(plugin, :on_crash)
      not timeout?(plugin.timeout) -> invalid(plugin, :timeout)
      true -> {:ok, plugin}
    end
  end

  defp plugin(module) when is_atom(module), do: plugin({module, []})
  defp plugin(other), do: {:error, {:not_a_plugin, other}}

  defp invalid(plugin, option),
    do: {:error, {:invalid_option, plugin.module, {option, Map.fetch!(plugin, option)}}}

  defp implements?(module) do
    Code.ensure_loaded?(module) and
      Enum.all?(Plugin.callbacks(), fn {name, arity} ->
        function_exported?(module, name, arity)
      end)
  end

  defp timeout?(timeout), do: timeout == :infinity or (is_integer(timeout) and timeout > 0)

  defp unique(plugins) do
    modules = Enum.map(plugins, & &1.module)

    case modules -- Enum.uniq(modules) do
      [] -> :ok
      [module | _more] -> {:error, {:duplicate_plugin, module}}
    end
  end

  defp tool({module, %Tool{} = tool}) do
    checks = [
      name: is_binary(tool.name),
      run: is_function(tool.run, 2),
      description: tool.description == nil or is_binary(tool.description),
      recover: tool.recover in [:unknown, :retry] or is_function(tool.recover, 3),
      cancel: tool.cancel == nil or is_function(tool.cancel, 2),
      drop_on_stop: is_boolean(tool.drop_on_stop),
      timeout: timeout?(tool.timeout)
    ]

    with nil <- Enum.find(checks, fn {_field, fine?} -> not fine? end),
         {:ok, root} <- root(tool.schema) do
      {:ok, {tool.name, module, {tool, root}}}
    else
      {:error, reason} -> {:error, {:invalid_tool, module, {tool.name, :schema, reason}}}
      {field, false} -> {:error, {:invalid_tool, module, {tool.name, field}}}
    end
  end

  defp tool({module, other}), do: {:error, {:invalid_tool, module, other}}

  defp root(nil), do: {:ok, nil}

  # As JSON, the way a model gets it. What that can't express is a mistake here
  # and not in some request.
  defp root(schema) do
    schema |> JSON.encode!() |> JSON.decode!() |> JSV.build()
  rescue
    error -> {:error, error}
  end

  defp chosen(by_name, choice) do
    Enum.find_value(choice, :ok, fn {name, module} ->
      brought = Map.get(by_name, name, [])

      if List.keymember?(brought, module, 1),
        do: nil,
        else: {:error, {:no_such_tool, name, module}}
    end)
  end

  defp only_one({name, [{name, _module, tool}]}, _choice), do: {:ok, {name, tool}}

  defp only_one({name, several}, choice) do
    case List.keyfind(several, choice[name], 1) do
      {_name, _module, tool} -> {:ok, {name, tool}}
      nil -> {:error, {:duplicate_tool, name, Enum.map(several, &elem(&1, 1))}}
    end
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
