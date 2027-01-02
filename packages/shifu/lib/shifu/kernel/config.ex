defmodule Shifu.Kernel.Config do
  @moduledoc """
  The plugins and tools of one Session, checked.

    * `plugins` - in the order they are asked
    * `pipeline` - for each callback the plugins that have it, in the same order
    * `tools` - by name, with the schemas ready to check values
    * `brought_by` - the plugin that each of them is from
    * `whole_tape` - the plugins that are shown the entries of every line, which is
      known once they have said what they bring
  """

  use TypedStructor

  alias Shifu.Kernel.Options
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.Schema
  alias Shifu.Plugin
  alias Shifu.PluginCrash
  alias Shifu.Session.Call
  alias Shifu.Tool

  # What each plugin may have besides its own options.
  @own [:as, :on_crash, :timeout, :init_timeout]
  @limit {:or, [:pos_integer, {:in, [:infinity]}]}
  @as Options.schema!(as: [type: :atom])
  @rest Options.schema!(
          on_crash: [type: {:in, [:skip, :fail_run]}],
          timeout: [type: @limit],
          init_timeout: [type: @limit]
        )

  typed_structor do
    field :plugins, [PluginConfig.t()], enforce: true
    field :pipeline, %{required(atom()) => [PluginConfig.t()]}, enforce: true
    field :tools, %{optional(String.t()) => tool()}, default: %{}
    field :brought_by, %{optional(String.t()) => Plugin.id()}, default: %{}
    field :whole_tape, [Plugin.id()], default: []
  end

  @typedoc "A tool, the schema of its input and that of its output."
  @type tool :: {Tool.t(), Schema.t(), Schema.t()}

  @type error ::
          {:not_a_plugin, module() | {:at, pos_integer()}}
          | {:options_not_a_list, module()}
          | {:no_callbacks, module()}
          | {:duplicate_plugin, Plugin.id()}
          | {:invalid_option, Plugin.id(), atom()}
          | {:invalid_tool, Plugin.id(), term()}
          | {:duplicate_tool, String.t(), [Plugin.id()]}
          | {:no_such_tool, String.t(), Plugin.id()}
          | {:missing_tool, String.t(), Plugin.id()}
          | PluginCrash.t()

  @doc "Checks how the plugins are configured. They have no tools yet."
  @spec new([Plugin.spec()]) :: {:ok, t()} | {:error, error()}
  def new(plugins) do
    with {:ok, plugins} <- plugins |> Enum.with_index(1) |> map_ok(&numbered/1),
         :ok <- unique(plugins),
         do: {:ok, %__MODULE__{plugins: plugins, pipeline: pipeline(plugins)}}
  end

  # Found out once, so that nobody has to look while the Session runs.
  defp pipeline(plugins) do
    Map.new(Plugin.callbacks(), fn {name, _arity} = callback ->
      {name, Enum.filter(plugins, &has?(&1, callback))}
    end)
  end

  @doc """
  Adds the tools that plugins bring.

  If several have the same name, `choice` says whose it is.
  """
  @spec with_tools(t(), [{Plugin.id(), [term()]}], %{optional(String.t()) => Plugin.id()}) ::
          {:ok, t()} | {:error, error()}
  def with_tools(%__MODULE__{} = config, brought, choice) do
    all = for {plugin, tools} <- brought, tool <- tools, do: {plugin, tool}

    with {:ok, tools} <- map_ok(all, &tool/1),
         by_name = Enum.group_by(tools, fn {name, _plugin, _tool} -> name end),
         :ok <- chosen(by_name, choice),
         {:ok, tools} <- map_ok(by_name, &only_one(&1, choice)) do
      brought_by = Map.new(tools, fn {name, plugin, _tool} -> {name, plugin} end)
      tools = Map.new(tools, fn {name, _plugin, tool} -> {name, tool} end)
      {:ok, %{config | tools: tools, brought_by: brought_by}}
    end
  end

  # What is no plugin may hold anything, so only its place is named.
  defp numbered({spec, number}),
    do: with(:error <- plugin(spec), do: {:error, {:not_a_plugin, {:at, number}}})

  defp plugin({module, opts}) when is_atom(module) and is_list(opts) do
    {own, opts} = Keyword.split(opts, @own)
    plugin = %PluginConfig{module: module, opts: opts}

    cond do
      not Code.ensure_loaded?(module) -> {:error, {:not_a_plugin, module}}
      not Enum.any?(Plugin.callbacks(), &has?(plugin, &1)) -> {:error, {:no_callbacks, module}}
      true -> with_own(plugin, Keyword.put_new(own, :on_crash, Plugin.mark(module) || :skip))
    end
  end

  defp plugin(module) when is_atom(module), do: plugin({module, []})
  defp plugin({module, _opts}) when is_atom(module), do: {:error, {:options_not_a_list, module}}
  defp plugin(_other), do: :error

  # With the alias first, as the error for the others names it.
  defp with_own(plugin, own) do
    with {:ok, as} <- own(plugin, Keyword.take(own, [:as]), @as),
         plugin = struct!(plugin, as),
         {:ok, rest} <- own(plugin, Keyword.delete(own, :as), @rest),
         do: {:ok, struct!(plugin, rest)}
  end

  defp own(plugin, opts, schema) do
    with {:error, %{key: key}} <- Options.validate(opts, schema),
         do: {:error, {:invalid_option, PluginConfig.id(plugin), key |> List.wrap() |> hd()}}
  end

  # Only once the module is loaded.
  defp has?(%PluginConfig{module: module}, {callback, arity}),
    do: function_exported?(module, callback, arity)

  defp timeout?(timeout), do: timeout == :infinity or (is_integer(timeout) and timeout > 0)

  defp count?(number), do: is_integer(number) and number >= 0

  @doc """
  Whether a call that is cut off now runs again. For most tools that is a failure, so they
  need to have another try left. If the Session was `closed?` it is none, but only a tool
  that may be tried again runs twice. Nobody waits any more for one from inside of another
  call.
  """
  @spec again?(t(), Call.t(), closed? :: boolean()) :: boolean()
  def again?(config, call, closed? \\ false)
  def again?(%__MODULE__{}, %Call{source: {:call, _holder}}, _closed?), do: false

  def again?(%__MODULE__{tools: tools}, %Call{tool: name, interrupted: interrupted}, closed?) do
    case tools do
      %{^name => {%Tool{resend: true}, _input, _output}} -> true
      %{^name => {%Tool{max_retries: max}, _input, _output}} when closed? -> max > 0
      %{^name => {%Tool{max_retries: max}, _input, _output}} -> max > interrupted
      _gone -> false
    end
  end

  @doc "Whether being cut off is no failure of a call of the tool with that name."
  @spec resend?(t(), String.t()) :: boolean()
  def resend?(%__MODULE__{tools: tools}, name),
    do: match?(%{^name => {%Tool{resend: true}, _input, _output}}, tools)

  defp unique(plugins) do
    ids = Enum.map(plugins, &PluginConfig.id/1)

    case ids -- Enum.uniq(ids) do
      [] -> :ok
      [id | _more] -> {:error, {:duplicate_plugin, id}}
    end
  end

  defp fork?(%Tool{run: run}), do: run in [:fork, :continue, :close]

  defp tool({plugin, %Tool{} = tool}) do
    checks = [
      name: is_binary(tool.name),
      run: fork?(tool) or is_function(tool.run, 2),
      description: tool.description == nil or is_binary(tool.description),
      timeout: timeout?(tool.timeout),
      # A fork isn't run by its plugin, so nobody would try that again.
      max_retries: count?(tool.max_retries) and (not fork?(tool) or tool.max_retries == 0),
      retry_delay: count?(tool.retry_delay),
      max_retry_delay: count?(tool.max_retry_delay),
      resend: is_boolean(tool.resend) and not (fork?(tool) and tool.resend),
      background: is_boolean(tool.background),
      internal: is_boolean(tool.internal)
    ]

    with nil <- Enum.find(checks, fn {_field, fine?} -> not fine? end),
         {:ok, input} <- schema(tool, :input_schema),
         {:ok, output} <- schema(tool, :output_schema) do
      {:ok, {tool.name, plugin, {tool, input, output}}}
    else
      {:error, what} -> {:error, {:invalid_tool, plugin, what}}
      {field, false} -> {:error, {:invalid_tool, plugin, {tool.name, field}}}
    end
  end

  defp tool({plugin, _other}), do: {:error, {:invalid_tool, plugin, :not_a_tool}}

  # A model has to know what the arguments are. `%{}` says that anything is fine.
  defp schema(%{internal: false, input_schema: nil} = tool, :input_schema),
    do: {:error, {tool.name, :input_schema, :missing}}

  defp schema(%{input_schema: nil}, :input_schema), do: {:ok, :any}

  defp schema(tool, field) do
    with {:error, reason} <- Schema.build(Map.fetch!(tool, field)),
         do: {:error, {tool.name, field, reason}}
  end

  defp chosen(by_name, choice) do
    Enum.find_value(choice, :ok, fn {name, plugin} ->
      brought = Map.get(by_name, name, [])

      if List.keymember?(brought, plugin, 1),
        do: nil,
        else: {:error, {:no_such_tool, name, plugin}}
    end)
  end

  defp only_one({name, [{name, _plugin, _of_it} = tool]}, _choice), do: {:ok, tool}

  defp only_one({name, several}, choice) do
    case List.keyfind(several, choice[name], 1) do
      {_name, _plugin, _of_it} = tool -> {:ok, tool}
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
