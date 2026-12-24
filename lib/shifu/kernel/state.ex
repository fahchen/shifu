defmodule Shifu.Kernel.State do
  @moduledoc """
  What the kernel holds in memory between two rounds.

    * `config` - the plugins and executors
    * `session` - the Session as of the last entry on the Tape
    * `broken` - plugins that crashed in a way that leaves their state behind
      the Tape. They are not called any more until the Session is computed again
      from the start.

  A broken plugin holds up everything that needs its answer, unless it was
  configured with `on_crash: :skip`.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.PluginConfig
  alias Shifu.PluginCrash
  alias Shifu.Session

  @enforce_keys [:config, :session]
  defstruct [:config, :session, broken: %{}]

  @type t :: %__MODULE__{
          config: Config.t(),
          session: Session.t(),
          broken: %{optional(module()) => PluginCrash.t()}
        }

  @doc """
  The state for an empty Tape.

  A plugin that can't even be initialized keeps the Session from starting.
  """
  @spec new(Config.t(), String.t()) :: {:ok, t()} | {:error, PluginCrash.t()}
  def new(%Config{} = config, session_id) do
    state = %__MODULE__{config: config, session: Session.new(session_id)}

    Enum.reduce_while(config.plugins, {:ok, state}, fn plugin, {:ok, state} ->
      case update_session(state, plugin, :init_session, plugin.opts) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:crash, crash} -> {:halt, {:error, crash}}
      end
    end)
  end

  @doc "The plugins to ask, in order: all but the broken ones that may be skipped."
  @spec plugins(t()) :: [PluginConfig.t()]
  def plugins(%__MODULE__{} = state),
    do: Enum.reject(state.config.plugins, &(&1.on_crash == :skip and broken?(state, &1)))

  @doc "The crash of the first plugin that holds everything up, if there is one."
  @spec blocked(t()) :: PluginCrash.t() | nil
  def blocked(%__MODULE__{} = state) do
    state
    |> plugins()
    |> Enum.find_value(&state.broken[&1.module])
  end

  @doc "Whether the plugin is broken."
  @spec broken?(t(), PluginConfig.t()) :: boolean()
  def broken?(%__MODULE__{broken: broken}, %PluginConfig{module: module}),
    do: is_map_key(broken, module)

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
          call.executor in state.config.drop_on_stop,
          do: id

    [stop | dropped |> Enum.sort() |> Enum.map(&Entry.call_finished(&1, :cancelled, nil))]
  end

  def with_consequences(%__MODULE__{}, %Entry{} = entry), do: [entry]

  @doc "Marks the plugin of a crash as broken."
  @spec break(t(), PluginCrash.t()) :: t()
  def break(%__MODULE__{} = state, %PluginCrash{plugin: module} = crash),
    do: %{state | broken: Map.put_new(state.broken, module, crash)}

  @doc """
  Lets a plugin update its part of the Session with `callback`.

  A plugin that may be skipped must not write `assigns`: others rely on them,
  and nobody would keep them up to date once it is skipped.
  """
  @spec update_session(t(), PluginConfig.t(), atom(), term()) ::
          {:ok, t()} | {:crash, PluginCrash.t()}
  def update_session(%__MODULE__{session: session} = state, plugin, callback, arg) do
    view = Session.view(session, plugin.module)

    case PluginConfig.call(plugin, callback, [view, arg]) do
      {:ok, %Session{assigns: assigns}}
      when plugin.on_crash == :skip and assigns != view.assigns ->
        PluginConfig.wrong_answer(plugin, callback, :skippable_plugin_wrote_assigns)

      {:ok, %Session{} = returned} ->
        {:ok, %{state | session: Session.merge(session, plugin.module, returned)}}

      {:ok, other} ->
        PluginConfig.wrong_answer(plugin, callback, {:not_a_session, other})

      {:crash, crash} ->
        {:crash, crash}
    end
  end
end
