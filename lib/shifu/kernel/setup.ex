defmodule Shifu.Kernel.Setup do
  @moduledoc """
  What plugins bring along, checked and put together.

  `Shifu.Kernel.LinePlugins` has them asked, and a line starts to work once that is done.
  """

  use TypedStructor

  alias Shifu.Kernel.Config
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.State
  alias Shifu.Plugin
  alias Shifu.PluginCrash

  typed_structor do
    @typedoc """
      * `state` - for an empty Tape
      * `children` - the processes of each plugin that has any, as its `init` names them:
        `Shifu.Kernel.Plugin` asks for their child specs
      * `parts` - what each plugin brought, to not ask it again when others change
      * `data` - the list of plugins all of this is from
      * `base` - the list on the Tape that `data` is to replace, `data` itself if it
        is there
    """

    field :state, State.t(), enforce: true
    field :children, [{Plugin.id(), [term()]}], enforce: true
    field :parts, [part()], default: []
    field :data, PluginList.t()
    field :base, PluginList.t()
  end

  @typedoc "What one plugin brings."
  @type part :: {Plugin.id(), map()}

  @parts [:tools, :private, :children, :required_tools, :whole_tape]

  @doc "Checks what `init` of a plugin answered, see `t:Shifu.Kernel.Callback.check/0`."
  @spec check(answer :: term()) :: {:ok, map()} | {:error, {:invalid_answer, term()}}
  def check(answer),
    do: if(parts?(answer), do: {:ok, answer}, else: {:error, {:invalid_answer, answer}})

  defp parts?(%{} = parts) when not is_struct(parts) do
    lists = Enum.map(@parts -- [:private, :whole_tape], &Map.get(parts, &1, []))

    Map.keys(parts) -- @parts == [] and is_map(Map.get(parts, :private, %{})) and
      is_boolean(Map.get(parts, :whole_tape, false)) and Enum.all?(lists, &is_list/1)
  end

  defp parts?(_other), do: false

  @doc "What a plugin brings, if its `init` worked."
  @spec part(PluginConfig.t(), {:ok, map()} | {:crash, PluginCrash.t()}) ::
          {:ok, part()} | {:crash, PluginCrash.t()}
  def part(%PluginConfig{} = plugin, answer),
    do: with({:ok, brought} <- answer, do: {:ok, {PluginConfig.id(plugin), brought}})

  @doc """
  Puts together what all plugins brought, for the Session with that ID.

  `choice` says which plugin a tool is from if several bring it.
  """
  @spec finish(Config.t(), String.t(), [part()], %{optional(String.t()) => Plugin.id()}) ::
          {:ok, t()} | {:error, Config.error()}
  def finish(%Config{} = config, id, parts, choice) do
    with {:ok, config} <- Config.with_tools(config, pick(parts, :tools, []), choice),
         :ok <- required(config, pick(parts, :required_tools, [])) do
      children =
        for {_plugin, [_first | _rest]} = children <- pick(parts, :children, []), do: children

      nothing = Map.new(config.plugins, &{PluginConfig.id(&1), %{}})
      private = Map.merge(nothing, Map.new(pick(parts, :private, %{})))
      state = State.new(config, id, private)
      whole = for {plugin, true} <- pick(parts, :whole_tape, false), do: plugin
      state = put_in(state.config.whole_tape, whole)
      {:ok, %__MODULE__{state: state, children: children, parts: parts}}
    end
  end

  @doc "Whether the change takes a plugin out of the list that a line with that state has."
  @spec removes?(t(), State.t()) :: boolean()
  def removes?(%__MODULE__{state: %{config: config}}, %State{config: before}),
    do: ids(before) -- ids(config) != []

  defp ids(%Config{plugins: plugins}), do: Enum.map(plugins, &PluginConfig.id/1)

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

  defp pick(parts, key, default),
    do: for({plugin, brought} <- parts, do: {plugin, Map.get(brought, key, default)})
end
