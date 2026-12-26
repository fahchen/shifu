defmodule Shifu.Kernel.Setup do
  @moduledoc """
  What has to work out before a Session starts.

  Plugins say here what they bring along. It runs in the process that starts the
  Session, so a plugin that takes its time holds up nobody else.
  """

  use TypedStructor

  require Logger

  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginTask
  alias Shifu.Kernel.State
  alias Shifu.Plugin

  typed_structor do
    @typedoc """
      * `state` - for an empty Tape
      * `children` - the processes of each plugin that has any
    """

    field :id, String.t(), enforce: true
    field :state, State.t(), enforce: true

    field :children, [{Plugin.id(), [Supervisor.child_spec() | {module(), term()} | module()]}],
      enforce: true
  end

  @parts [:tools, :private, :children, :required_tools]

  @doc """
  Asks the plugins what they bring.

    * `:id` - of the Session
    * `:plugins` - see `Shifu.start_session/1`
    * `:tools` - which plugin a tool is from if several bring it
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, Config.error()}
  def new(opts) do
    id = Keyword.fetch!(opts, :id)
    agent = Names.via({:agent, id})

    with {:ok, config} <- Config.new(opts[:plugins]),
         {:ok, parts} <- init(config.pipeline.init, agent),
         {:ok, config} <- Config.with_tools(config, pick(parts, :tools, []), opts[:tools]),
         :ok <- required(config, pick(parts, :required_tools, [])) do
      children =
        for {_plugin, [_first | _rest]} = children <- pick(parts, :children, []), do: children

      nothing = Map.new(config.plugins, &{PluginConfig.id(&1), %{}})
      private = Map.merge(nothing, Map.new(pick(parts, :private, %{})))
      state = State.new(config, id, private)
      {:ok, %__MODULE__{id: id, state: state, children: children}}
    end
  end

  defp required(config, required_tools) do
    missing =
      for {plugin, names} <- required_tools,
          name <- names,
          not is_map_key(config.tools, name),
          do: {name, plugin}

    case missing do
      [] -> :ok
      [{name, plugin} | _more] -> {:error, {:missing_tool, name, plugin}}
    end
  end

  defp init([], _agent), do: {:ok, []}

  defp init(plugins, agent) do
    task = PluginTask.start(fn -> Enum.reduce_while(plugins, {:ok, []}, &init(&1, &2, agent)) end)

    case PluginTask.await(task) do
      {{:done, {:ok, parts}}, task} -> {:ok, warn(task.notices, Enum.reverse(parts))}
      {{:done, {:crash, crash}}, _task} -> {:error, crash}
      {{:crash, crash}, _task} -> {:error, crash}
    end
  end

  # Nobody follows the Session yet.
  defp warn(notices, parts) do
    for {:left_processes, plugin, _init} <- notices do
      Logger.warning(
        "#{inspect(plugin)}.init left linked processes, which were ended. " <>
          "Those that have to stay belong in :children"
      )
    end

    parts
  end

  defp init(plugin, {:ok, parts}, agent) do
    # It may fetch what it needs. Only whoever starts the Session waits for it.
    patient = %{plugin | timeout: plugin.init_timeout}

    with {:ok, brought} <- PluginConfig.call(patient, :init, [agent, plugin.opts]),
         {:ok, brought} <- check(plugin, brought) do
      {:cont, {:ok, [{PluginConfig.id(plugin), brought} | parts]}}
    else
      crash -> {:halt, crash}
    end
  end

  defp check(plugin, %{} = parts) when not is_struct(parts) do
    lists = Enum.map(@parts -- [:private], &Map.get(parts, &1, []))

    if Map.keys(parts) -- @parts == [] and is_map(Map.get(parts, :private, %{})) and
         Enum.all?(lists, &is_list/1),
       do: {:ok, parts},
       else: PluginConfig.wrong_answer(plugin, :init, {:invalid_answer, parts})
  end

  defp check(plugin, other),
    do: PluginConfig.wrong_answer(plugin, :init, {:invalid_answer, other})

  defp pick(parts, key, default),
    do: for({plugin, brought} <- parts, do: {plugin, Map.get(brought, key, default)})
end
