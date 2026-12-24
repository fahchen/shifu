defmodule Shifu.Plugin do
  @moduledoc ~S"""
  Decides what a Session does next and what gets written to its Tape.

  A plugin is a set of pure functions. Its state lives on the Session, the way
  state lives on a `Plug.Conn`:

    * `assigns` is shared. Every plugin can write it and the last one wins.
    * `private` belongs to the plugin. Nobody else can read or write it.

  Only `c:init_session/2` and `c:apply_entry/2` change state, the other
  callbacks just read it. Both must depend on nothing but their arguments: the
  state is computed again from the Tape after a restart, and also for a draft
  that may never be written. So no messages, no clock and no random numbers.
  The time is in the entry. State holds plain data only.

      defmodule MyApp.Pause do
        use Shifu.Plugin

        def init_session(session, _opts), do: put_private(session, :paused, false)

        def apply_entry(session, %{type: :custom, data: %{by: :app, name: "paused"}}),
          do: put_private(session, :paused, true)

        def apply_entry(session, %{type: :custom, data: %{by: :app, name: "resumed"}}),
          do: put_private(session, :paused, false)

        def apply_entry(session, _entry), do: session

        def check_entry(%{private: %{paused: true}}, %{type: :call_requested}),
          do: {:hold, :paused}

        def check_entry(_session, _entry), do: :ok
      end

  `use Shifu.Plugin` imports the functions of this module and fills in the
  callbacks a plugin leaves out: they keep the state as it is, propose nothing
  and let everything pass. The two optional callbacks are not filled in.

  ## From a proposal to the Tape

    1. The first plugin whose `c:propose/1` has entries decides.
    2. Every `c:prepare_entry/2` runs, in the order of the plugins. Each gets the
       entry as the one before left it.
    3. Every `c:check_entry/2` sees what would be written. The strictest answer
       wins, so their order doesn't matter.
    4. It is written, and `c:apply_entry/2` runs.

  What comes from outside, like inputs and results, starts at 2. A stop from the
  user or the application is only applied: nobody can prevent it.

  A loop plugin usually goes last. A module can be configured once per Session.
  """

  alias Shifu.Entry
  alias Shifu.Executor
  alias Shifu.Session

  @typedoc """
  How a plugin is configured.

  `:on_crash` is for the kernel. The other options go to the callbacks that
  take options.
  """
  @type spec :: module() | {module(), keyword()}

  @typedoc """
  What to do next.

  `{:ok, entries}` asks the kernel to write entries as one group. `{:wait,
  reason}` keeps later plugins from being asked, and the reason shows up in the
  status of the Session. With `:after`, plugins are asked again after that many
  milliseconds even if nothing happened.
  """
  @type step ::
          :pass
          | {:ok, [Entry.t(), ...]}
          | {:wait, reason :: term()}
          | {:wait, reason :: term(), [{:after, pos_integer()}]}

  @doc "Puts the initial values into `assigns` and `private`."
  @callback init_session(Session.t(), opts :: keyword()) :: Session.t()

  @doc """
  Says what to do next, without changing anything.

  It should look at nothing but the Session. The first plugin that doesn't answer
  `:pass` decides. If other plugins deny its proposal and nothing gets written,
  the next plugin is asked. Plugins are also asked when no Run is open, but not
  while one is being stopped: nothing may start then, and the kernel ends it.
  """
  @callback propose(Session.t()) :: step()

  @doc """
  Changes an entry before it is checked and written.

  It returns the entry, possibly with other content. Change it with
  `%{entry | data: data}`: a new struct counts as a crash. Arguments, content,
  values and metadata may change. The type, executor, source, IDs, outcome and name
  may not.

  With a list it adds custom entries before or after the original. They are
  written together or not at all. Other plugins don't get to prepare them, but
  they check them.

  For the same call it has to give the same: a call that is held is prepared
  again each time it is proposed. If the arguments change each time, nobody can
  approve them.

  `entry.position` is `nil` here.
  """
  @callback prepare_entry(Session.t(), Entry.t()) :: Entry.t() | [Entry.t(), ...]

  @doc """
  Says whether an entry may be written.

  It sees exactly what would be, also the custom entries that come with it. An
  answer counts for all of them, and the strictest one wins: deny, then hold.
  Every entry comes through here, also custom ones of plugins this one doesn't
  know, so the last clause should answer `:ok` to anything.

    * `:ok` lets it pass
    * `{:hold, reason}` is for new calls only. The call is not written, and is
      asked about again when it is proposed again.
    * `{:deny, reason}` rejects it. A call is written with the outcome `:denied`
      and never starts. A result is written as `:result_denied`, which says that
      the call did run. There is no result to deny if it was cancelled or is
      unknown. Anything else is not written.

  `entry.position` is `nil`, except when a call is about to run again whose
  outcome is unknown.
  """
  @callback check_entry(Session.t(), Entry.t()) ::
              :ok | {:hold, reason :: term()} | {:deny, reason :: term()}

  @doc """
  Updates `assigns` and `private` with an entry.

  The kernel has already updated the rest of the Session, so a call can be
  looked up by its ID even if this entry finishes it.
  """
  @callback apply_entry(Session.t(), Entry.t()) :: Session.t()

  @doc """
  Processes the plugin brings along, such as one that listens to a chat channel.

  They run under a supervisor of their own and outlive a restart of the agent.
  Anything with a beginning and an end should be a call instead.
  """
  @callback child_specs(Shifu.agent(), opts :: keyword()) :: [
              Supervisor.child_spec() | {module(), term()} | module()
            ]

  @doc """
  Executors the plugin brings along, by name.

  One that the application registers under the same name wins. Two plugins with
  the same name need the application to register it.
  """
  @callback executors(opts :: keyword()) :: %{optional(String.t()) => Executor.spec()}

  @optional_callbacks child_specs: 2, executors: 1

  @doc false
  defmacro __using__(_opts) do
    quote do
      @behaviour Shifu.Plugin
      @before_compile Shifu.Plugin
      import Shifu.Plugin
    end
  end

  # At the end, when it is known which callbacks the plugin has.
  @doc false
  defmacro __before_compile__(env) do
    for {callback, default} <- defaults(), not Module.defines?(env.module, callback), do: default
  end

  defp defaults do
    [
      {{:init_session, 2},
       quote do
         @impl Shifu.Plugin
         def init_session(session, _opts), do: session
       end},
      {{:propose, 1},
       quote do
         @impl Shifu.Plugin
         def propose(_session), do: :pass
       end},
      {{:prepare_entry, 2},
       quote do
         @impl Shifu.Plugin
         def prepare_entry(_session, entry), do: entry
       end},
      {{:check_entry, 2},
       quote do
         @impl Shifu.Plugin
         def check_entry(_session, _entry), do: :ok
       end},
      {{:apply_entry, 2},
       quote do
         @impl Shifu.Plugin
         def apply_entry(session, _entry), do: session
       end}
    ]
  end

  @doc "Stores a value all plugins can read."
  @spec assign(Session.t(), term(), term()) :: Session.t()
  def assign(%Session{} = session, key, value),
    do: %{session | assigns: Map.put(session.assigns, key, value)}

  @doc "Stores a value only this plugin can read."
  @spec put_private(Session.t(), term(), term()) :: Session.t()
  def put_private(%Session{} = session, key, value),
    do: %{session | private: Map.put(session.private, key, value)}

  @doc """
  Whether a call of this executor is not finished yet, in the background too.
  """
  @spec running?(Session.t(), String.t()) :: boolean()
  def running?(%Session{calls: calls}, executor) do
    Enum.any?(calls, fn {_id, call} -> call.executor == executor and call.outcome == nil end)
  end

  @doc """
  Whether the open Run is being stopped. Without an open Run there is nothing to
  stop.
  """
  @spec stopping?(Session.t()) :: boolean()
  def stopping?(%Session{run: run}), do: run != nil and run.stopped_at != nil

  @doc "Whether the Run still waits for a call."
  @spec busy?(Session.t()) :: boolean()
  def busy?(%Session{calls: calls}) do
    Enum.any?(calls, fn {_id, call} -> call.mode == :foreground and call.outcome == nil end)
  end

  @doc """
  Proposes a call.

  Without a `:source` the kernel fills in the plugin that proposed it. See
  `Shifu.Entry.call_requested/3` for the options.
  """
  @spec call(String.t(), term(), keyword()) :: Entry.t()
  def call(executor, args \\ %{}, opts \\ []), do: Entry.call_requested(executor, args, opts)

  @doc "Proposes to stop one call. Other plugins can deny it."
  @spec stop_call(Entry.call_id()) :: Entry.t()
  def stop_call(call_id) when is_integer(call_id), do: Entry.stop_requested(call_id)

  @doc "Proposes to move a call to the background."
  @spec defer(Entry.call_id(), map()) :: Entry.t()
  def defer(call_id, meta \\ %{}), do: Entry.call_deferred(call_id, nil, meta)

  @doc "Proposes an input, for instance one that was kept waiting."
  @spec input(term()) :: Entry.t()
  def input(content), do: Entry.input_received(nil, content)

  @doc """
  Builds a custom entry, to propose it or to write it next to another one.

  `:version` says which format the data has, 1 by default.
  """
  @spec custom(String.t(), term(), [{:version, pos_integer()}]) :: Entry.t()
  def custom(name, data, opts \\ []), do: Entry.custom(name, data, Keyword.take(opts, [:version]))

  @doc "Proposes to finish the Run."
  @spec run_finished(term()) :: Entry.t()
  def run_finished(reason \\ :done), do: Entry.run_finished(reason)
end
