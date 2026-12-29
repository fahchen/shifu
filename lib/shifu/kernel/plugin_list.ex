defmodule Shifu.Kernel.PluginList do
  @moduledoc """
  The list of plugins as it is written to the Tape, in a `:configured` entry.

    * `plugins` - all of them as `{module, options}`, in order
    * `tools` - which plugin a tool is from if several bring it
    * `branches` - the named lists for branches
    * `given` - what the application has given the last time it gave `:plugins`, `nil`
      if it never did. It is kept apart from the list itself, which changes at runtime,
      so that a Session that is opened again can tell whether the application has
      changed its mind.
  """

  alias Shifu.Kernel.Config
  alias Shifu.Plugin

  @type spec :: {module(), keyword()}
  @type given :: %{plugins: [spec()], tools: map(), branches: map()}
  @type t :: %{plugins: [spec()], tools: map(), branches: map(), given: given() | nil}

  @type change ::
          {:add, Plugin.spec(), before :: Plugin.id() | nil}
          | {:update, Plugin.id(), keyword()}
          | {:remove, Plugin.id()}
          | {:rewind, t() | nil}

  @doc """
  What the application gives in the options of a Session, checked as far as that can
  be done without asking a plugin. `nil` without `:plugins`.
  """
  @spec given(keyword()) :: {:ok, given() | nil} | {:error, term()}
  def given(opts) do
    tools = Keyword.get(opts, :tools, %{})
    branches = Keyword.get(opts, :branches, %{})

    case Keyword.get(opts, :plugins) do
      nil ->
        without_plugins(tools: tools, branches: branches)

      plugins ->
        with {:ok, _config} <- Config.new(plugins),
             {:ok, branches} <- branches(branches),
             do: {:ok, %{plugins: specs(plugins), tools: tools, branches: branches}}
    end
  end

  # They go with a list, and there is none to go with.
  defp without_plugins(options) do
    case Enum.find(options, fn {_option, value} -> value != %{} end) do
      nil -> {:ok, nil}
      {option, _value} -> {:error, {:needs_plugins, option}}
    end
  end

  defp specs(plugins), do: Enum.map(plugins, &spec/1)

  defp spec(module) when is_atom(module), do: {module, []}
  defp spec(other), do: other

  defp branches(%{} = branches) do
    Enum.reduce_while(branches, {:ok, %{}}, fn {name, branch}, {:ok, done} ->
      case branch(name, branch) do
        {:ok, plugins} -> {:cont, {:ok, Map.put(done, name, plugins: plugins)}}
        {:error, reason} -> {:halt, {:error, {:invalid_branch, name, reason}}}
      end
    end)
  end

  defp branches(_other), do: {:error, {:invalid_option, {:branches, :not_a_map}}}

  defp branch(name, _branch) when not is_binary(name), do: {:error, :name_not_a_string}

  defp branch(_name, plugins: plugins) when is_list(plugins) do
    with {:ok, _config} <- Config.new(plugins), do: {:ok, specs(plugins)}
  end

  defp branch(_name, _other), do: {:error, :needs_plugins}

  @doc """
  The list a Session is to have, given what the application gives now and what is on
  the Tape, which ends at `position`.
  """
  @spec decide(given() | nil, t() | nil, non_neg_integer()) ::
          {:ok, t()} | {:error, :no_plugin_list}
  def decide(nil, nil, 0),
    do: {:ok, %{plugins: [], tools: %{}, branches: %{}, given: nil}}

  def decide(nil, nil, _position), do: {:error, :no_plugin_list}
  def decide(nil, on_tape, _position), do: {:ok, on_tape}
  def decide(given, %{given: given} = on_tape, _position), do: {:ok, on_tape}
  def decide(given, _on_tape, _position), do: {:ok, Map.put(given, :given, given)}

  @doc """
  The plugins of a list. One that was written while `:on_crash` could be `:stop` has it
  as `:fail_run`: what such a plugin guards doesn't go on without it either.
  """
  @spec plugins(t()) :: [spec()]
  def plugins(%{plugins: plugins}) do
    for {module, opts} <- plugins do
      if opts[:on_crash] == :stop,
        do: {module, Keyword.put(opts, :on_crash, :fail_run)},
        else: {module, opts}
    end
  end

  @doc """
  The list after a change. Whether it works is for whoever asks the plugins to find
  out.
  """
  @spec change(t(), change()) :: {:ok, t()} | {:error, term()}
  # That of the path a rewind goes back to, or the one of now if that has none. What
  # the application has given stays, so it doesn't count as new the next time.
  def change(list, {:rewind, nil}), do: {:ok, list}
  def change(list, {:rewind, earlier}), do: {:ok, %{earlier | given: list.given}}

  def change(list, {:add, plugin, nil}),
    do: {:ok, %{list | plugins: Enum.concat(list.plugins, [spec(plugin)])}}

  def change(list, {:add, plugin, before}) do
    with {:ok, at} <- index(list, before),
         do: {:ok, %{list | plugins: List.insert_at(list.plugins, at, spec(plugin))}}
  end

  def change(list, {:update, id, opts}) do
    with {:ok, at} <- index(list, id),
         {:ok, spec} <- with_options(id, opts),
         do: {:ok, %{list | plugins: List.replace_at(list.plugins, at, spec)}}
  end

  def change(list, {:remove, id}) do
    with {:ok, at} <- index(list, id),
         do: {:ok, %{list | plugins: List.delete_at(list.plugins, at)}}
  end

  # The alias is a part of what names the plugin, so it stays.
  defp with_options({module, as}, opts), do: {:ok, {module, Keyword.put(opts, :as, as)}}

  defp with_options(module, opts) do
    case Keyword.get(opts, :as) do
      nil -> {:ok, {module, opts}}
      as -> {:error, {:invalid_option, module, {:as, as}}}
    end
  end

  defp index(list, id) do
    case Enum.find_index(list.plugins, &(id(&1) == id)) do
      nil -> {:error, {:no_such_plugin, id}}
      at -> {:ok, at}
    end
  end

  defp id({module, opts}) do
    case Keyword.get(opts, :as) do
      nil -> module
      as -> {module, as}
    end
  end

  @doc """
  The arguments of a fork with the plugins it names as a list in `:plugins`, checked
  as far as that can be done without asking a plugin. `list` is that of the line it
  is from, which has the names.
  """
  @spec for_fork(t(), map()) :: {:ok, map()} | {:error, term()}
  def for_fork(list, %{config: name} = args) do
    case list.branches do
      %{^name => [plugins: plugins]} ->
        {:ok, args |> Map.delete(:config) |> Map.put(:plugins, plugins)}

      _no_such_one ->
        {:error, {:no_such_config, name}}
    end
  end

  def for_fork(_list, %{plugins: plugins} = args) do
    with {:ok, _config} <- Config.new(plugins),
         plugins = specs(plugins),
         :ok <- storable(%{plugins: plugins, tools: %{}, branches: %{}, given: nil}),
         do: {:ok, %{args | plugins: plugins}}
  end

  def for_fork(_list, args), do: {:ok, args}

  @doc """
  The list of a branch that is opened with `plugins`, from that of the line it is
  from, which it keeps without them.
  """
  @spec of_branch(t(), [spec()] | nil) :: t()
  def of_branch(list, nil), do: list

  def of_branch(list, plugins) do
    ids = Enum.map(plugins, &id/1)
    tools = Map.filter(list.tools, fn {_tool, plugin} -> plugin in ids end)
    %{list | plugins: plugins, tools: tools}
  end

  @doc """
  Whether all of the list can be read again after a restart, and by newly compiled
  code. Anonymous functions, processes, references and ports can't. The error says
  where one is, never what it is.
  """
  @spec storable(t()) ::
          :ok | {:error, {:unstorable_option, Plugin.id(), term()}}
  def storable(list) do
    given = if list.given, do: [list.given.plugins], else: []
    branches = for {_name, branch} <- list.branches, do: branch[:plugins]
    lists = [list.plugins | branches ++ given]

    # What `:tools` names is checked against the plugins, so it is storable already.
    lists
    |> Enum.concat()
    |> Enum.find_value(:ok, &unstorable/1)
  end

  defp unstorable({_module, opts} = plugin) do
    Enum.find_value(opts, fn {name, value} ->
      if not storable?(value), do: {:error, {:unstorable_option, id(plugin), name}}
    end)
  end

  defp storable?(fun) when is_function(fun),
    do: :erlang.fun_info(fun, :type) == {:type, :external}

  defp storable?(term) when is_pid(term) or is_reference(term) or is_port(term), do: false
  defp storable?([head | tail]), do: storable?(head) and storable?(tail)
  defp storable?(map) when is_map(map), do: storable?(Map.to_list(map))
  defp storable?(tuple) when is_tuple(tuple), do: storable?(Tuple.to_list(tuple))
  defp storable?(_other), do: true
end
