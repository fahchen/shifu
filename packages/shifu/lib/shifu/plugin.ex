defmodule Shifu.Plugin do
  @moduledoc ~S"""
  Decides what a Session does next and what gets written to its Tape, and brings
  the tools for it.

  Its state lives on the Session, the way state lives on a `Plug.Conn`:

    * `assigns` is shared. Plugins, tools and the application can set any key, and the
      last one wins.
    * `private` belongs to the plugin. Nobody else can read or write it.

  Whatever changes it is on the Tape. The simplest way is `assign/2`: an entry with a
  value for `assigns`, which the kernel puts in there once it is written.

      def prepare_entry(_session, %{type: :input_received, data: %{content: "/plan"}} = entry),
        do: {entry, [assign(:mode, :plan)]}

  `private`, and values that depend on earlier ones, change in `c:apply_entry/2`.
  The other callbacks just read the state. What must not be changed by others belongs
  in `private`.

  State holds plain data only, and no secrets: all of it is stored with a snapshot now
  and then. A plugin that needs a secret gets it in the callback that uses it.

      defmodule MyApp.Files do
        use Shifu.Plugin

        @impl true
        def init(_thread, opts) do
          root = Keyword.fetch!(opts, :root)

          edit = %Shifu.Tool{
            name: "edit_file",
            description: "Writes a file.",
            input_schema: %{
              type: "object",
              properties: %{path: %{type: "string"}, content: %{type: "string"}},
              required: ["path", "content"]
            },
            output_schema: %{type: "string"},
            run: fn args, _context -> write(root, args) end
          }

          %{tools: [edit]}
        end

        @impl true
        def check_entry(_session, %{type: :call_requested, data: %{tool: "edit_file"} = data}) do
          if Path.basename(data.args["path"]) == ".env", do: {:deny, "off limits"}, else: :ok
        end
      end

  ## Callbacks

  Every callback is optional, and a plugin has those it needs. When a Session
  starts, the kernel finds out which plugin has which, and never asks one for
  something it doesn't have:

  | without | |
  | --- | --- |
  | `c:init/2` | it brings no tools, no state and no processes |
  | `c:propose/1` | it proposes nothing |
  | `c:prepare_entry/2` | entries stay as they are |
  | `c:revise_entry/2` | they stay as they were prepared |
  | `c:check_entry/2` | everything may be written |
  | `c:apply_entry/2` | its state stays as it is |

  A module that has none of them is no plugin, and the Session doesn't start. If no
  plugin has a `c:propose/1`, the Session only records what it is sent.

  Put `@impl true` in front of each. A callback with a misspelled name is one that
  the plugin doesn't have, so a `c:check_entry/2` that should deny something would
  let everything pass. With `@impl true` the compiler warns about it.

  `use Shifu.Plugin` imports the functions of this module. It also adds a last clause
  to each callback of the plugin that gets an entry: one that no other clause is for
  stays as it is, may be written and changes no state. So a plugin only names what it
  is about, and isn't broken by what others write.

  That goes for a case somebody forgot in `c:check_entry/2`, too: it passes, and
  nothing says so. A plugin that guards something had better name every case, or
  end with a clause that denies the calls it doesn't know.

  ## From a proposal to the Tape

    1. The first plugin whose `c:propose/1` has entries decides.
    2. Every `c:prepare_entry/2` runs, in the order of the plugins. Each gets the
       entry as the one before left it. What they add starts here as well.
    3. Every `c:revise_entry/2` runs, in the reverse order. Few plugins have one.
    4. The kernel checks the arguments of a call against the input schema of
       its tool.
    5. Every `c:check_entry/2` sees what would be written. The strictest answer
       wins, so their order doesn't matter.
    6. It is written, and `c:apply_entry/2` runs. Values for `assigns` are in there by
       then.

  The order of the plugins is the one the application configures, and it is the
  same for every entry.

  What comes from outside, like inputs and results, starts at 2. A stop from the
  user or the application is only applied: nobody can prevent it.

  ## Crashes

  Callbacks run outside the process of the line, each in a process of its own,
  and only one group of entries at a time. A callback that raises, exits, takes its process
  down or takes too long counts as a crash. It is asked again 0.2, 0.4, 0.8, 1.6 and 3.2
  seconds later, and the application gets `{:plugin_crashed, crash}` each time. Whatever it
  was asked about waits until it works, and so do the other messages of that line. Calls
  that run go on, and other lines aren't touched. `Shifu.ask_again/1` has it asked at once.

  A stop still works. It cuts a group short, and what the group was about is asked again
  after the stop. The result of a call that is being stopped has one try only.

  A plugin that breaks then too, about 6 seconds after the first time, is given up, and
  the application gets `{:plugin_failed, plugin}`. The plugin says what comes next:

      use Shifu.Plugin, on_crash: :fail_run

    * `:skip`, the default: the Session goes on without it. None of its callbacks is
      called any more until the line is started again or the plugin is configured
      differently.
    * `:fail_run`: the Run fails. What goes on in it is stopped, and it ends with the status
      `:failed` and the reason `{:plugin_crashed, plugin}`. What it was asked about
      isn't written, and whoever sent it gets the crash as the answer. Only the result of a
      call is a fact: that there was one is written as `:result_denied`. The next input has
      the plugin asked again. Without an open Run there is nothing to fail.

  **A plugin that guards something has to be `:fail_run`.** What is skipped checks nothing
  any more: without the one that asks for approval, calls run unapproved, and without the
  one that takes out secrets, they are on the Tape for good. So is one that others can't
  do without, such as the one that asks the model. If a plugin has `c:check_entry/2` or
  `c:revise_entry/2` and nobody has said which it is, there is a warning at the start.

  Each time it is asked counts by itself. So a plugin that breaks on every `delete_files` is
  given up, also while everything else works.

  A plugin that breaks on what is on the Tape already, such as after a restart, has the
  same pauses.

  Shifu has a process for each plugin, which runs its callbacks and the tools it brings, and
  starts the processes in `:children`. If that one breaks, the calls of those tools end as
  an error. It is started again after the same pauses, with what `init` brought before, and
  the processes start again with it. The Session does nothing meanwhile, and the
  application gets `{:plugin_crashed, crash}` with `nil` as the callback. The sixth time in
  a row the plugin is given up as after `init`, see there.

  `c:apply_entry/2` must depend on nothing but its arguments: the state is
  computed again from the Tape after a restart, and also for entries that may
  never be written. No messages, no clock and no random numbers. The time is in
  the entry. The other callbacks may look outside, but don't count on being
  asked once. What has to last goes on the Tape, as a custom entry.

  They must not call the Session they run for: it waits for them. A process that a
  callback starts and links to doesn't outlive it. What has to go on is a call, or a
  process in `:children`.

  ## Options

  A plugin is configured as a module or as `{module, options}`. Four options are
  for the kernel, the others go to `c:init/2`:

    * `:as` - an alias, to have the same plugin more than once, see below
    * `:timeout` - how many milliseconds a callback may take, 5000 by default
    * `:init_timeout` - the same for `c:init/2`, 30000 by default. Nothing waits for it
      but the start of the Session. After that the processes in `:children` have as long
      to start, all together.
    * `:on_crash` - `:skip` or `:fail_run`, in place of what the plugin says itself, see
      above. `assigns` of a plugin that is skipped stay as they are, so one that waits
      for them to change may wait forever. Whether that is safe is up to the application.

  `c:init/2` doesn't get these, so a plugin needs other names for options of its own.

  ## The same plugin more than once

  Then each needs another alias, with the option `:as`. One of them may go without:

      plugins: [
        {MyApp.Files, root: "lib"},
        {MyApp.Files, as: :docs, root: "docs", prefix: "docs_"},
        MyApp.Loop
      ]

  Each has its own `private` and crashes on its own. The alias is an atom. Wherever a
  plugin is named, on the Tape as well, that is the module without an alias, and
  `{module, alias}` with one, see `t:id/0`. So the first one above is `MyApp.Files`, and
  the second `{MyApp.Files, :docs}`. What was written under another alias, or without
  one, is no longer its own once the alias changes.

  A plugin that looks for its own entries finds its name in `session.plugin`, which is
  right with and without an alias. `__MODULE__` is only right without:

      def prepare_entry(%{plugin: me}, %{data: %{by: me}} = entry), do: entry

  An alias keeps apart what the kernel knows of a plugin, but not what a plugin chooses
  itself. For names of tools, and the keys of `name/2`, it needs an option of its own,
  such as `:prefix` above. Keys in `assigns` are shared as well.
  """

  import Shifu.Entry, only: [is_position: 1]

  alias Shifu.Entry
  alias Shifu.Kernel.LineName
  alias Shifu.Kernel.Options
  alias Shifu.Session
  alias Shifu.Tool

  @meta [meta: [type: {:custom, Options, :map, []}, default: %{}]]
  @use_schema Options.schema!(on_crash: [type: {:in, [:skip, :fail_run]}])
  @call_now_schema Options.schema!([line: [type: {:or, [nil, :string]}, default: nil]] ++ @meta)
  @custom_schema Options.schema!([version: [type: :integer, default: 1]] ++ @meta)

  @typedoc "How a plugin is configured."
  @type spec :: module() | {module(), keyword()}

  @typedoc """
  Which plugin of a Session it is: its module, or `{module, alias}` if it is configured
  with `:as`.
  """
  @type id :: module() | {module(), alias :: atom()}

  @typedoc """
  What a plugin brings along.

    * `:tools` - what its calls and those of others can run
    * `:private` - its own state for an empty Tape
    * `:children` - processes, such as one that listens to a chat channel. They run
      under a supervisor of their own, and start again when the line does. Use
      `name/2` to find them. They start after `Shifu.start_session/1` has returned,
      plugin by plugin, and no plugin is asked before all of them have. So one of them
      must not wait for the Session while it starts, but in its `handle_continue`. If one
      doesn't start, or its child spec is wrong, none of the plugin runs, and the
      application gets `:plugin_processes_failed`. The Session goes on. A change of the
      options ends the processes that aren't as before, and only then asks for the new
      child specs.
    * `:required_tools` - names of tools that it calls and that another plugin
      brings. If one is missing, the Session doesn't start.
    * `:whole_tape` - `true` for a plugin whose state is about what has happened,
      such as what was spent or which files were changed, so a rewind must not take
      it back. Its `c:apply_entry/2` is shown every entry of the Tape: also those of
      other lines and those that a rewind has left. Those of one line come in order,
      and there is no order between two lines. The Session it gets is that of its own
      line, so of a call elsewhere it has to keep what it needs itself, by
      `Shifu.Entry.position/1`. What it assigns counts for its line. A line that goes on
      from where a call is open has an outcome of its own for that call, `:cancelled` with
      `:forked` or `:rewound`, which says nothing about the call itself.
  """
  @type parts :: %{
          optional(:tools) => [Tool.t()],
          optional(:private) => map(),
          optional(:children) => [Supervisor.child_spec() | {module(), term()} | module()],
          optional(:required_tools) => [String.t()],
          optional(:whole_tape) => boolean()
        }

  @typedoc """
  What to do next.

  `{:ok, entries}` asks the kernel to write entries as one group. `{:wait,
  reason}` keeps later plugins from being asked, and the reason shows up in the
  status of the Session. With `:after`, plugins are asked again after that many
  milliseconds even if nothing happened, or right away if that is over already. No
  entries are the same as `:pass`.

  A Run goes on until every plugin passes and none of its foreground calls is open. So
  `:wait` keeps it open, and so does a call that is held. `{:fail, reason}` has it end as
  failed: what goes on in it is stopped, and nobody opens the next one for what it was
  about.

  Without a Run, `:run` opens one of the kind `:model`, in which plugins are asked again. A
  call opens one of the kind `:call`. `{:wait, reason}` keeps later plugins from doing
  so, and the line is idle all the same.

  What goes on until the line is idle may take several Runs. The first one after that has
  `fresh: true` in its `:run_started`, so whatever a plugin keeps for that long goes there.

  `:run` in a Run and `:fail` without one are wrong answers, which is a crash.
  """
  @type step ::
          :pass
          | {:ok, [Entry.t()]}
          | {:wait, reason :: term()}
          | {:wait, reason :: term(), [{:after, integer()}]}
          | :run
          | {:fail, reason :: term()}

  @doc """
  Says what the plugin brings along. Asked when the Session starts. If it crashes or
  takes too long, the Session doesn't start. It is asked again if all processes of the
  line have to be restarted, and then up to 5 more times if it breaks. After that
  `:on_crash` counts: the line goes on without the plugin, or is given up. For the main line
  that is the whole Session.
  """
  @callback init(Shifu.thread(), opts :: keyword()) :: parts()

  @doc """
  Says what to do next, without changing anything.

  It should look at nothing but the Session. The first plugin that doesn't answer
  `:pass` decides. If other plugins deny its proposal and nothing gets written,
  the next plugin is asked. The same goes if an entry isn't allowed, such as to stop a call
  that is over: then nothing of the proposal is written, and the
  application gets a notice. Plugins are also asked when no Run is open, but not
  while one is being stopped: nothing may start then, and the kernel ends it.
  """
  @callback propose(Session.t()) :: step()

  @doc """
  Changes an entry before it is checked and written.

  It returns the entry, possibly with other content. Change it with
  `%{entry | data: data}`. Arguments, content, values and metadata may change, and
  whether a call starts in the background, see `Shifu.Tool`. The type, tool, source, IDs,
  outcome and name may not.

  A model that gets the name of a tool wrong is corrected in its answer, before
  anything comes of it. Then the calls, the results and the conversation all have the
  right name, and the model knows its call again:

      def prepare_entry(_session, %{data: %{value: %{tools: [_first | _more]}}} = entry),
        do: update_in(entry.data.value.tools, fn tools -> Enum.map(tools, &rename/1) end)

      defp rename(%{name: "Edit"} = tool), do: %{tool | name: "edit_file"}
      defp rename(tool), do: tool

  With `{entry, added}` it adds custom entries and values for `assigns`, which come
  right after the entry. They are written together or not at all.

  Each added entry is prepared as well, by all plugins from the first to the
  last. So one that removes secrets gets to see it wherever it stands, and any
  may add more. That includes the plugin that added it. If it adds to every
  entry, it has to leave out its own:

      def prepare_entry(%{plugin: me}, %{data: %{by: me}} = entry), do: entry
      def prepare_entry(_session, entry), do: {entry, [custom("seen", entry.type)]}

  An added entry says in `beside` at which position the one is that it was added to. More
  than 100 for one entry count as a crash of the plugin that added the last.

  For the same call it has to give the same: a call that is held is prepared
  again each time it is proposed. If the arguments change each time, nobody can
  approve them.

  The entry has no position here, its `number` is `nil`.
  """
  @callback prepare_entry(Session.t(), Entry.t()) :: Entry.t() | {Entry.t(), added :: [Entry.t()]}

  @doc """
  Changes an entry once more, after every plugin has prepared it.

  The plugins that have it are asked in the reverse order, each once for an entry.
  So the first plugin has the last word: one that takes secrets out can stand first,
  and also sees what those behind it put in.

      def revise_entry(_session, %{type: :custom_recorded} = entry),
        do: update_in(entry.data.data, &without_secrets/1)

  The rules are those of `c:prepare_entry/2`, but it returns nothing except the
  entry. It can't add any: they would have to be prepared again. What was added
  before is revised as well, each entry by itself.
  """
  @callback revise_entry(Session.t(), Entry.t()) :: Entry.t()

  @doc """
  Says whether an entry may be written.

  It sees exactly what would be, also what was added to it. An
  answer counts for all of them, and the strictest one wins: deny, then hold.
  Every entry comes through here, also custom ones of plugins this one doesn't
  know. With `use Shifu.Plugin`, what no clause is for passes.

    * `:ok` lets it pass
    * `{:hold, reason}` is for new calls only. The call is not written, and is
      asked about again when it is proposed again. The application gets the reason
      for one that it has pushed, and has to send it again.
    * `{:deny, reason}` rejects it. A call is written with the outcome `:denied`
      and never starts, and its arguments stay. One that was pushed is not
      written, and the application gets the reason. A result is written as
      `:result_denied`, which says that the call did run, and what it returned is
      not. An unknown outcome stays unknown, with `{:denied, reason}` in place of
      what the tool says. There is nothing to deny if a call was cancelled.
      Anything else is not written.

  The entry has no position here, its `number` is `nil`.

  This is about the Tape. What a tool streams with `emit`, and the message of an
  exception in the log, don't come through here.
  """
  @callback check_entry(Session.t(), Entry.t()) ::
              :ok | {:hold, reason :: term()} | {:deny, reason :: term()}

  @doc """
  Updates `assigns` and `private` with an entry. A change to anything else in the
  Session has no effect, and the application gets a notice of the first one.

  The kernel has already updated the rest of the Session, so a call can be
  looked up by its ID even if this entry finishes it. The values of an `:assigns_changed`
  entry are in `assigns` already, and a plugin that sets the same key here has the
  last word.
  """
  @callback apply_entry(Session.t(), Entry.t()) :: Session.t()

  @callbacks [
    init: 2,
    propose: 1,
    prepare_entry: 2,
    revise_entry: 2,
    check_entry: 2,
    apply_entry: 2
  ]
  @optional_callbacks @callbacks

  @doc false
  @spec callbacks() :: keyword(arity())
  def callbacks, do: @callbacks

  @doc false
  defmacro __using__(opts) do
    mark = Options.validate!(opts, @use_schema)[:on_crash]

    quote do
      @behaviour Shifu.Plugin
      @before_compile Shifu.Plugin
      import Shifu.Plugin

      @doc false
      def __on_crash__, do: unquote(mark)
    end
  end

  @doc false
  # What a loaded module says of itself, `nil` if nothing.
  @spec mark(module()) :: :skip | :fail_run | nil
  def mark(module),
    do: if(function_exported?(module, :__on_crash__, 0), do: module.__on_crash__())

  # Without a line, or they would count as untested code of the plugin. Generated,
  # because a plugin may have clauses that cover everything.
  @generated [line: 0, generated: true]

  # At the end, when it is known which callbacks the plugin has.
  @doc false
  defmacro __before_compile__(env),
    do:
      for({callback, clause} <- last_clauses(), Module.defines?(env.module, callback), do: clause)

  defp last_clauses do
    [
      {{:prepare_entry, 2},
       quote(@generated, do: def(prepare_entry(_session, entry), do: entry))},
      {{:revise_entry, 2}, quote(@generated, do: def(revise_entry(_session, entry), do: entry))},
      {{:check_entry, 2}, quote(@generated, do: def(check_entry(_session, _entry), do: :ok))},
      {{:apply_entry, 2}, quote(@generated, do: def(apply_entry(session, _entry), do: session))}
    ]
  end

  @doc """
  The name for a process a plugin brings along.

      def init(thread, _opts),
        do: %{children: [{MyApp.Browser, name: name(thread, MyApp.Browser)}]}

  Tools reach it with `name(context.thread, MyApp.Browser)`. `key` has to be unique in
  the Session.

  A fork with a plugin that the line it is from has too, with the same options,
  uses that one's process. With other options it gets a process of its own, under the
  same key: `name/2` finds that of the line first, and else the shared one.
  """
  @spec name(Shifu.thread(), term()) :: GenServer.name()
  def name({:via, Registry, {registry, {:thread, session_id}}}, key),
    do: {:via, Registry, {registry, {:child, session_id, key}}}

  # What `init` of a plugin with processes of its own gets on a fork.
  def name({:via, LineName, {:own, line}}, key),
    do: {:via, Registry, {Shifu.Registry, {:child, line, key}}}

  # On a line: its own process, and without one that of the line it is from.
  def name({:via, LineName, {:thread, line}}, key), do: {:via, LineName, {:child, line, key}}

  @doc """
  Changes `assigns` in `c:apply_entry/2`.

  Anywhere else it has no effect, use `assign/2` there.
  """
  @spec assign(Session.t(), term(), term()) :: Session.t()
  def assign(%Session{} = session, key, value),
    do: %{session | assigns: Map.put(session.assigns, key, value)}

  @doc """
  Proposes a value for `assigns`, or adds it to another entry.

      def propose(%{assigns: %{mode: _mode}}), do: :pass
      def propose(_session), do: {:ok, [assign(:mode, :plan)]}

  It is an entry, and the kernel puts the value into `assigns` once that is written. In
  `c:apply_entry/2` it is too late for one, use `assign/3` there.

  It replaces the value. The whole new one is written each time, so a long list that
  grows is better kept with a custom entry for each item and `c:apply_entry/2`. For
  several keys in one entry there is `Shifu.Entry.assigns_changed/1`.
  """
  @spec assign(term(), term()) :: Entry.t()
  def assign(key, value) when not is_struct(key, Session),
    do: Entry.assigns_changed(%{key => value})

  @doc "Stores a value only this plugin can read."
  @spec put_private(Session.t(), term(), term()) :: Session.t()
  def put_private(%Session{} = session, key, value),
    do: %{session | private: Map.put(session.private, key, value)}

  @doc """
  Whether a call of this tool is not finished yet, in the background too.
  """
  @spec running?(Session.t(), String.t()) :: boolean()
  def running?(%Session{calls: calls}, tool) do
    Enum.any?(calls, fn {_id, call} -> call.tool == tool and call.outcome == nil end)
  end

  @doc """
  Whether a position comes after another one, going by the path of the Session: numbers
  only tell that within one line.

      def apply_entry(session, %{type: :call_finished, data: %{call_id: id}}),
        do: if(later?(session, id, session.private.last), do: ..., else: session)

  A position that isn't on the path, such as one that a rewind has left, comes before all
  that is. So does `{"main", 0}`, to start with.
  """
  @spec later?(Session.t(), Entry.from(), Entry.from()) :: boolean()
  def later?(%Session{} = session, one, other), do: Session.later?(session, one, other)

  @doc """
  Whether the open Run is being stopped. Without an open Run there is nothing to
  stop.
  """
  @spec stopping?(Session.t()) :: boolean()
  def stopping?(%Session{run: run}), do: run != nil and run.stopping

  @doc "Whether the open Run still waits for a call."
  @spec busy?(Session.t()) :: boolean()
  def busy?(%Session{calls: calls}) do
    Enum.any?(calls, fn {_id, call} -> call.mode == :foreground and call.outcome == nil end)
  end

  @doc """
  Runs a tool from a process that the plugin has brought along, and waits for how that ends.

  It doesn't wait for the next Run: it goes with the one that is open, and opens one if there
  is none. The model doesn't see it. The answers are those of `Shifu.Tool.call/4`, which is
  for a tool. `thread` is the one that `init` got. `:line` is for a fork that uses the process.
  Never call it from a callback.
  """
  @spec call_now(Shifu.thread(), String.t(), term(), meta: map(), line: Entry.line()) ::
          {:ok, {Entry.outcome(), term()}} | {:rejected, term()} | {:error, term()}
  def call_now(thread, tool, args, opts \\ []) do
    opts = Options.validate!(opts, @call_now_schema)
    source = {:app, Base.url_encode64(:crypto.strong_rand_bytes(12))}
    meta = Map.put_new(opts[:meta], :message, false)
    entry = Entry.call_requested(tool, args, source: source)
    Shifu.call_now(thread, opts[:line], put_in(entry.data.meta, meta))
  end

  @doc """
  How the calls have ended that end with an entry though it is no `:call_finished`: with the
  `:run_restarted` or the `:run_finished` of a Run that was cut off.

  Each is what its `:call_finished` would be if somebody had been there to write it, at the
  position of that entry. So a plugin that follows its calls takes these the same way:

      def apply_entry(session, %{type: type} = entry) when type in [:run_restarted, :run_finished],
        do: entry |> lost_calls(session) |> Enum.reduce(session, &apply_entry(&2, &1))
  """
  @spec lost_calls(Entry.t(), Session.t()) :: [Entry.t()]
  def lost_calls(%Entry{type: type} = entry, %Session{calls: calls})
      when type in [:run_restarted, :run_finished] do
    at = Entry.position(entry)

    for {id, %{lost_at: ^at, outcome: outcome}} <- Enum.sort(calls) do
      value = if outcome == :unknown, do: :lost

      %{
        Entry.call_finished(id, outcome, value)
        | line: entry.line,
          number: entry.number,
          written_at: entry.written_at
      }
    end
  end

  def lost_calls(%Entry{}, %Session{}), do: []

  @doc """
  Proposes a call.

  The keys of the arguments may be atoms if the tool has a schema for them: they are
  written as strings.

  Without a `:source` the kernel fills in the plugin that proposed it. See
  `Shifu.Entry.call_requested/3` for the options.
  """
  @spec call(String.t(), term(), keyword()) :: Entry.t()
  def call(tool, args \\ %{}, opts \\ []), do: Entry.call_requested(tool, args, opts)

  @doc "Proposes to stop one call. Other plugins can deny it."
  @spec stop_call(Entry.call_id(), map()) :: Entry.t()
  def stop_call(call_id, meta \\ %{}) when is_position(call_id),
    do: Entry.stop_requested(call_id, nil, meta)

  @doc "Proposes to move a call to the background."
  @spec defer(Entry.call_id(), map()) :: Entry.t()
  def defer(call_id, meta \\ %{}), do: Entry.call_deferred(call_id, meta)

  @doc """
  Proposes an input, for instance one that was kept waiting. Its source is the plugin,
  unless `:source` says something else, which is a string.
  """
  @spec input(term(), source: String.t(), meta: map()) :: Entry.t()
  def input(content, opts \\ []),
    do: Entry.input_received(nil, content, Keyword.put_new(opts, :source, nil))

  @doc """
  Builds a custom entry, to propose it or to write it next to another one.

  `:version` says which format the data has, 1 by default. `:meta` is a map for what
  isn't part of the data.
  """
  @spec custom(String.t(), term(), [{:version, pos_integer()} | {:meta, map()}]) :: Entry.t()
  def custom(name, data, opts \\ []),
    do: Entry.custom_recorded(name, data, Options.validate!(opts, @custom_schema))
end
