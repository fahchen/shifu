defmodule Shifu.Kernel.State do
  @moduledoc """
  What the kernel holds in memory between two rounds.

    * `config` - the plugins and tools
    * `session` - the Session as of the last entry on the Tape
    * `skipped` - the crash of each plugin with `on_crash: :skip` that had one.
      They are not called any more until the Session is started again.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.PluginConfig
  alias Shifu.PluginCrash
  alias Shifu.Session
  alias Shifu.Tool

  @enforce_keys [:config, :session]
  defstruct [:config, :session, skipped: %{}]

  @type t :: %__MODULE__{
          config: Config.t(),
          session: Session.t(),
          skipped: %{optional(module()) => PluginCrash.t()}
        }

  @doc "The state for an empty Tape, with what each plugin starts from."
  @spec new(Config.t(), String.t(), %{optional(module()) => map()}) :: t()
  def new(%Config{} = config, session_id, private) do
    tools =
      for {name, {%Tool{internal: false} = tool, _input, _output}} <- config.tools,
          into: %{},
          do: {name, Map.take(tool, [:description, :input_schema, :output_schema])}

    session = %{Session.new(session_id) | tools: tools, private: private}
    %__MODULE__{config: config, session: session}
  end

  @doc "The plugins to ask, in order: all but the skipped ones."
  @spec plugins(t()) :: [PluginConfig.t()]
  def plugins(%__MODULE__{skipped: skipped} = state),
    do: Enum.reject(state.config.plugins, &is_map_key(skipped, &1.module))

  @doc "Leaves out the plugin of a crash from here on."
  @spec skip(t(), PluginCrash.t()) :: t()
  def skip(%__MODULE__{} = state, %PluginCrash{plugin: module} = crash),
    do: %{state | skipped: Map.put(state.skipped, module, crash)}

  @doc "Lets a plugin update its part of the Session with an entry."
  @spec apply_entry(t(), PluginConfig.t(), Entry.t()) :: {:ok, t()} | {:crash, PluginCrash.t()}
  def apply_entry(%__MODULE__{session: session} = state, plugin, entry) do
    view = Session.view(session, plugin.module)

    case PluginConfig.call(plugin, :apply_entry, [view, entry]) do
      {:ok, %Session{} = returned} ->
        {:ok, %{state | session: Session.merge(session, plugin.module, returned)}}

      {:ok, other} ->
        PluginConfig.wrong_answer(plugin, :apply_entry, {:not_a_session, other})

      {:crash, crash} ->
        {:crash, crash}
    end
  end
end
