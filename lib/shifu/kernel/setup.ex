defmodule Shifu.Kernel.Setup do
  @moduledoc """
  What plugins bring along, checked and put together.

  `Shifu.Kernel.PluginManager` asks them, and a Session starts to work once that is
  done.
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
      * `children` - the processes of each plugin that has any
      * `parts` - what each plugin brought, to not ask it again when others change
      * `data` - the list of plugins all of this is from
      * `base` - the list on the Tape that `data` is to replace, `data` itself if it
        is there
      * `restart` - after a change, the plugins whose processes are not those from
        before
      * `draining` - the tools of each plugin that is gone and has processes, which
        stay while one of these runs
    """

    field :state, State.t(), enforce: true
    field :children, [{Plugin.id(), [Supervisor.child_spec()]}], enforce: true
    field :parts, [part()], default: []
    field :data, PluginList.t()
    field :base, PluginList.t()
    field :restart, [Plugin.id()], default: []
    field :draining, %{optional(Plugin.id()) => [String.t()]}, default: %{}
  end

  @typedoc "What one plugin brings."
  @type part :: {Plugin.id(), map()}

  @parts [:tools, :private, :children, :required_tools, :whole_tape]

  @doc "Checks what `init` of a plugin answered."
  @spec part(PluginConfig.t(), {:ok, term()} | {:crash, PluginCrash.t()}) ::
          {:ok, part()} | {:crash, PluginCrash.t()}
  def part(%PluginConfig{} = plugin, answer) do
    with {:ok, brought} <- answer,
         {:ok, brought} <- check(plugin, brought),
         do: {:ok, {PluginConfig.id(plugin), brought}}
  end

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

  @doc "The names of the tools that a plugin brought."
  @spec tool_names(t(), Plugin.id()) :: [String.t()]
  def tool_names(%__MODULE__{parts: parts}, plugin) do
    for {^plugin, brought} <- parts, tool <- Map.get(brought, :tools, []), do: tool.name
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

  defp check(plugin, %{} = parts) when not is_struct(parts) do
    lists = Enum.map(@parts -- [:private, :whole_tape], &Map.get(parts, &1, []))

    if Map.keys(parts) -- @parts == [] and is_map(Map.get(parts, :private, %{})) and
         is_boolean(Map.get(parts, :whole_tape, false)) and Enum.all?(lists, &is_list/1),
       do: check_children(plugin, parts),
       else: PluginConfig.wrong_answer(plugin, :init, {:invalid_answer, parts})
  end

  defp check(plugin, other),
    do: PluginConfig.wrong_answer(plugin, :init, {:invalid_answer, other})

  # They start later, when nobody waits for the answer any more.
  defp check_children(plugin, parts) do
    children = parts |> Map.get(:children, []) |> Enum.map(&Supervisor.child_spec(&1, []))

    case :supervisor.check_childspecs(children, :never) do
      :ok -> {:ok, Map.put(parts, :children, children)}
      {:error, reason} -> PluginConfig.wrong_answer(plugin, :init, {:invalid_children, reason})
    end
  rescue
    error -> PluginConfig.wrong_answer(plugin, :init, {:invalid_children, error})
  end

  defp pick(parts, key, default),
    do: for({plugin, brought} <- parts, do: {plugin, Map.get(brought, key, default)})
end
