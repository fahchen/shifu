defmodule Shifu.Kernel.State do
  @moduledoc """
  What the kernel holds in memory between two groups.

    * `config` - the plugins and tools
    * `session` - the Session of a line as of the last entry on the Tape
    * `lines` - how the lines of the Tape are to each other, as of that entry
    * `skipped` - the last crash of each plugin with `on_crash: :skip` that broke with
      every try. They are not called any more until the line is started again.
    * `last_input` - the position of the last input on the path, without those that a
      rewind has left
    * `last_run` - how the last Run of the line ended
    * `lost` - background calls of a fork lost since its last Run began, newest first
    * `restarts` - how often in a row Runs of the line were cut off by a crash
    * `closed?` - the Session was closed, and no Run has started or gone on since
    * `work_since` - when a fork began with what it is to report next
    * `model?` - whether a Run of kind `:model` is part of that
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Draft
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
    field :last_input, Entry.position()
    field :last_run, {Entry.status(), reason :: term()}
    field :lost, [Entry.call_id()], default: []
    field :restarts, non_neg_integer(), default: 0
    field :closed?, boolean(), default: false
    field :work_since, DateTime.t()
    field :model?, boolean(), default: false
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
    session = Session.skip(state.session, entry)
    %{note(state, entry) | lines: Lines.add(state.lines, entry), session: session}
  end

  def record(%__MODULE__{} = state, entry) do
    session = state.session |> Session.record(entry) |> Session.prune(entry)
    %{note_on_path(state, entry) | lines: Lines.add(state.lines, entry), session: session}
  end

  @doc "The same as `note/2` for an entry that is on the path of the line."
  @spec note_on_path(t(), Entry.t()) :: t()
  def note_on_path(%__MODULE__{} = state, %Entry{type: :input_received, data: data} = entry)
      when data.source != "rewind",
      do: %{note(state, entry) | last_input: Entry.position(entry)}

  def note_on_path(%__MODULE__{} = state, %Entry{} = entry), do: note(state, entry)

  @doc "Takes note of what an entry says of the line itself, which the Session doesn't keep."
  @spec note(t(), Entry.t()) :: t()
  def note(
        %__MODULE__{session: %{line: line}} = state,
        %Entry{type: :fork_started, line: line} = entry
      ),
      do: %{state | work_since: entry.written_at}

  def note(
        %__MODULE__{session: %{line: line}} = state,
        %Entry{type: :run_started, line: line, data: data} = entry
      )
      when line != "main" do
    %{
      state
      | closed?: false,
        lost: [],
        work_since: state.work_since || entry.written_at,
        model?: state.model? or data.kind == :model
    }
  end

  def note(%__MODULE__{session: %{line: line}} = state, %Entry{type: :run_started, line: line}),
    do: %{state | closed?: false}

  def note(
        %__MODULE__{session: %{line: line}} = state,
        %Entry{type: :run_finished, line: line, data: data}
      ),
      do: %{
        state
        | last_run: {data.status, data.reason},
          restarts: if(data.status == :failed, do: state.restarts, else: 0)
      }

  def note(
        %__MODULE__{session: %{line: line}} = state,
        %Entry{
          type: :call_finished,
          line: line,
          data: %{
            call_id: {line, _number} = id,
            outcome: :unknown,
            value: :restarted,
            meta: %{restarted: true}
          }
        }
      )
      when line != "main",
      do: %{state | lost: [id | state.lost]}

  def note(
        %__MODULE__{session: %{line: line}} = state,
        %Entry{type: :run_restarted, line: line, data: data}
      ) do
    count = if data.reason == :session_closed, do: 0, else: 1
    %{state | restarts: state.restarts + count, closed?: false}
  end

  def note(%__MODULE__{session: %{line: line}} = state, %Entry{type: :session_closed, line: line}),
      do: %{state | closed?: true}

  def note(
        %__MODULE__{session: %{line: line}} = state,
        %Entry{type: :fork_reported, line: line, data: %{fork: line}}
      ),
      do: %{state | work_since: nil, model?: false}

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

  @doc "Lets a plugin update its part of the Session with an entry, and asks it with `ask`."
  @spec apply_entry(t(), PluginConfig.t(), Entry.t(), Draft.ask()) ::
          {:ok, t()} | {:crash, PluginCrash.t()}
  def apply_entry(%__MODULE__{session: session} = state, plugin, entry, ask) do
    id = PluginConfig.id(plugin)
    view = Session.view(session, id)

    with {:ok, changed} <- ask.(plugin, :apply_entry, [view, entry], &changed(&1, id, &2)),
         do: {:ok, %{state | session: Session.merge(session, id, Map.merge(view, changed))}}
  end

  # The answer goes from one process to another, and each time the Session is copied. So it
  # is only what the plugin has changed.
  defp changed(%Session{} = returned, id, [view, _entry]) do
    ignored = Session.ignored(view, returned)
    if ignored != [], do: Callback.tell({:ignored_change, id, ignored})
    ours = Map.take(returned, [:assigns, :private])
    {:ok, Map.reject(ours, fn {field, value} -> value === Map.fetch!(view, field) end)}
  end

  defp changed(other, _id, _args), do: {:error, {:not_a_session, other}}
end
