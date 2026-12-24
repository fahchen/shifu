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
      for {name, {%Tool{schema: schema} = tool, _root}} when schema != nil <- config.tools,
          into: %{},
          do: {name, %{description: tool.description, schema: schema}}

    session = %{Session.new(session_id) | tools: tools, private: private}
    %__MODULE__{config: config, session: session}
  end

  @doc "The plugins to ask, in order: all but the skipped ones."
  @spec plugins(t()) :: [PluginConfig.t()]
  def plugins(%__MODULE__{skipped: skipped} = state),
    do: Enum.reject(state.config.plugins, &is_map_key(skipped, &1.module))

  @doc """
  What is written for an entry that nobody prevents: itself, and with a stop the
  end of the calls that give up their results to it.

  It is one group, so whatever breaks, such a result can't get in between.
  """
  @spec with_consequences(t(), Entry.t()) :: [Entry.t()]
  def with_consequences(%__MODULE__{} = state, %Entry{type: :stop_requested, data: data} = stop) do
    dropped =
      for {id, %{outcome: nil} = call} <- state.session.calls,
          data.target == id or (data.target == :run and call.mode == :foreground),
          call.tool in state.config.drop_on_stop,
          do: id

    [stop | dropped |> Enum.sort() |> Enum.map(&Entry.call_finished(&1, :cancelled, nil))]
  end

  def with_consequences(%__MODULE__{}, %Entry{} = entry), do: [entry]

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
