defmodule Shifu.Kernel.Setup do
  @moduledoc """
  What has to work out before a Session starts.

  Plugins say here what they bring along. It runs in the process that starts the
  Session, so a plugin that takes its time holds up nobody else.
  """

  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginTask
  alias Shifu.Kernel.State

  @enforce_keys [:id, :state, :children]
  defstruct [:id, :state, :children]

  @typedoc """
    * `state` - for an empty Tape
    * `children` - the processes of each plugin that has any
  """
  @type t :: %__MODULE__{
          id: String.t(),
          state: State.t(),
          children: [{module(), [Supervisor.child_spec() | {module(), term()} | module()]}]
        }

  @parts [:tools, :private, :children]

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
         {:ok, parts} <- init(config.plugins, agent),
         {:ok, config} <- Config.with_tools(config, pick(parts, :tools, []), opts[:tools]) do
      children =
        for {_module, [_first | _rest]} = children <- pick(parts, :children, []), do: children

      state = State.new(config, id, Map.new(pick(parts, :private, %{})))
      {:ok, %__MODULE__{id: id, state: state, children: children}}
    end
  end

  defp init(plugins, agent) do
    task = PluginTask.start(fn -> Enum.reduce_while(plugins, {:ok, []}, &init(&1, &2, agent)) end)

    case PluginTask.await(task) do
      {{:done, {:ok, parts}}, _task} -> {:ok, Enum.reverse(parts)}
      {{:done, {:crash, crash}}, _task} -> {:error, crash}
      {{:crash, crash}, _task} -> {:error, crash}
    end
  end

  defp init(plugin, {:ok, parts}, agent) do
    with {:ok, brought} <- PluginConfig.call(plugin, :init, [agent, plugin.opts]),
         {:ok, brought} <- check(plugin, brought) do
      {:cont, {:ok, [{plugin.module, brought} | parts]}}
    else
      crash -> {:halt, crash}
    end
  end

  defp check(plugin, %{} = parts) when not is_struct(parts) do
    if Map.keys(parts) -- @parts == [] and is_map(Map.get(parts, :private, %{})) and
         is_list(Map.get(parts, :tools, [])) and is_list(Map.get(parts, :children, [])),
       do: {:ok, parts},
       else: PluginConfig.wrong_answer(plugin, :init, {:invalid_answer, parts})
  end

  defp check(plugin, other),
    do: PluginConfig.wrong_answer(plugin, :init, {:invalid_answer, other})

  defp pick(parts, key, default),
    do: for({module, brought} <- parts, do: {module, Map.get(brought, key, default)})
end
