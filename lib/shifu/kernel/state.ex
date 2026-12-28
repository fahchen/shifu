defmodule Shifu.Kernel.State do
  @moduledoc """
  What the kernel holds in memory between two rounds.

    * `config` - the plugins and tools
    * `session` - the Session of a line as of the last entry on the Tape
    * `lines` - how the lines of the Tape are to each other, as of that entry
    * `skipped` - the last crash of each plugin with `on_crash: :skip` that broke with
      every try. They are not called any more until the line is started again.
    * `forked_at` - when the line was opened, if it is a branch
    * `ended` - how the last Run of the line ended, and where
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Plugin
  alias Shifu.PluginCrash
  alias Shifu.Session
  alias Shifu.Tool

  typed_structor do
    field :config, Config.t(), enforce: true
    field :session, Session.t(), enforce: true
    field :lines, Lines.t(), default: %Lines{}
    field :skipped, %{optional(Plugin.id()) => PluginCrash.t()}, default: %{}
    field :forked_at, DateTime.t()
    field :ended, {Entry.position(), term(), map()}
  end

  @typedoc "An entry to go on with, `{:off, entry}` if it is not on the path of the line."
  @type step :: Entry.t() | {:off, Entry.t()}

  @doc "The state for an empty Tape, with what each plugin starts from."
  @spec new(Config.t(), String.t(), %{optional(Plugin.id()) => map()}) :: t()
  def new(%Config{} = config, session_id, private) do
    tools =
      for {name, {%Tool{internal: false} = tool, _input, _output}} <- config.tools,
          into: %{},
          do: {name, Map.take(tool, [:description, :input_schema, :output_schema])}

    session = %{Session.new(session_id) | tools: tools, private: private}
    %__MODULE__{config: config, session: session}
  end

  @doc "Takes the next entry as far as that is up to the kernel. No plugin sees it."
  @spec record(t(), step()) :: t()
  def record(%__MODULE__{} = state, {:off, entry}) do
    {entry, lines} = Lines.add(state.lines, entry)
    state = note(state, entry)
    %{state | lines: lines, session: Session.skip(state.session, entry)}
  end

  def record(%__MODULE__{} = state, entry) do
    {entry, lines} = Lines.add(state.lines, entry)
    session = state.session |> Session.record(entry) |> Session.prune(entry)
    %{note(state, entry) | lines: lines, session: session}
  end

  @doc "Takes note of what an entry says of the line itself, which the Session doesn't keep."
  @spec note(t(), Entry.t()) :: t()
  def note(
        %__MODULE__{forked_at: nil, session: %{branch: branch}} = state,
        %Entry{type: :branched, branch: branch} = entry
      ),
      do: %{state | forked_at: entry.written_at}

  def note(
        %__MODULE__{session: %{branch: branch}} = state,
        %Entry{type: :run_finished, branch: branch, data: data} = entry
      ),
      do: %{state | ended: {entry.position, data.reason, data.meta}}

  def note(%__MODULE__{} = state, %Entry{}), do: state

  @doc "The plugins that have a callback, in order and without the skipped ones."
  @spec plugins(t(), atom()) :: [PluginConfig.t()]
  def plugins(%__MODULE__{skipped: skipped, config: config}, callback),
    do:
      config.pipeline
      |> Map.fetch!(callback)
      |> Enum.reject(&is_map_key(skipped, PluginConfig.id(&1)))

  @doc "Leaves out the plugin of a crash from here on."
  @spec skip(t(), PluginCrash.t()) :: t()
  def skip(%__MODULE__{} = state, %PluginCrash{plugin: id} = crash),
    do: %{state | skipped: Map.put(state.skipped, id, crash)}

  @doc "Lets a plugin update its part of the Session with an entry."
  @spec apply_entry(t(), PluginConfig.t(), Entry.t()) :: {:ok, t()} | {:crash, PluginCrash.t()}
  def apply_entry(%__MODULE__{session: session} = state, plugin, entry) do
    id = PluginConfig.id(plugin)
    view = Session.view(session, id)

    case PluginConfig.call(plugin, :apply_entry, [view, entry]) do
      {:ok, %Session{} = returned} ->
        changed = Session.ignored(view, returned)
        if changed != [], do: EntryPipeline.tell({:ignored_change, id, changed})
        {:ok, %{state | session: Session.merge(session, id, returned)}}

      {:ok, other} ->
        PluginConfig.wrong_answer(plugin, :apply_entry, {:not_a_session, other})

      {:crash, crash} ->
        {:crash, crash}
    end
  end
end
