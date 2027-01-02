defmodule Shifu.Entry do
  @moduledoc """
  One record of a Tape.

  The same struct is used before and after writing. `number` is `nil` until the kernel
  has written the entry, so only an entry with a number is a fact. `nil` sorts after
  every number in Elixir: never compare a number that may still be `nil`.

  ## Fields

    * `line` - the line it is on: `"main"`, or the name of a fork, such as `"21"` or
      `"21/3"`. Filled in by the kernel.
    * `number` - place in its line, from 1. Filled in by the kernel.
    * `written_at` - when it was written. Filled in by the kernel.
    * `type` - one of the types below
    * `version` - format of `data`. For `:custom_recorded` it belongs to whoever writes
      the entry, and the kernel takes any. For the other types it belongs to the
      kernel, and is 2, see `known_version?/1`.
    * `data` - the content, a map. Its keys are fixed for each type, see below. A
      `:custom_recorded` entry has a `data` of its own in there, which may be anything.

  ## Types

  | type | data |
  | --- | --- |
  | `:run_started` | `kind`, `fresh` |
  | `:run_restarted` | `run`, `reason`, `kept`, `again` |
  | `:run_finished` | `run`, `status`, `reason` |
  | `:input_received` | `input_id`, `source`, `content` |
  | `:call_requested` | `tool`, `args`, `background`, `source`, and `fork` if it is about a fork |
  | `:call_deferred` | `call_id` |
  | `:call_awaited` | `call_id` |
  | `:call_finished` | `call_id`, `outcome`, `value` |
  | `:stop_requested` | `stop_id`, `target` |
  | `:assigns_changed` | `entry_id`, `by`, `assigns`, `beside` |
  | `:custom_recorded` | `entry_id`, `by`, `name`, `data`, `beside` |
  | `:plugins_changed` | `plugins`, `tools`, `forks`, `given` |
  | `:fork_started` | `from` |
  | `:thread_rewound` | `from`, `rewind_id` |
  | `:fork_reported` | `fork`, `outcome`, `value`, `calls`, `at` |
  | `:fork_closed` | `calls`, `reason` |
  | `:session_closed` | |

  The name of a type is a noun and what happened to it, and the function that builds
  such an entry has the same name.

  `:run_started` and `:run_finished` are the two ends of a Run, see `Shifu.Session.Run`.
  Its ID is the position of the first one, which is `run` in the second. `kind` is
  `:model` for one that asks the model, and `:call` for one that only waits for calls that
  the application or a plugin has started. `fresh` says whether the line was idle before
  it, so those that follow from each other can be told on the Tape. `status` says how it
  ended:

  | status | reason | |
  | --- | --- | --- |
  | `:completed` | `nil` | nothing was left to do in it |
  | `:cancelled` | `:stopped` | somebody stopped it |
  | `:cancelled` | `:forked`, `:rewound` | a line goes on from the middle of it |
  | `:failed` | `{:model_failed, reason}` | what `Shifu.Plugins.DefaultLoop` says of a request that failed. Another loop may give another reason. |
  | `:failed` | `{:plugin_crashed, plugin}` | a plugin broke with every try, see `:on_crash` in `Shifu.Plugin` |
  | `:crashed` | `:run_crashed`, `:thread_restarted` | it kept breaking, last by that. See `:max_run_restarts` in `Shifu.start_session/1` |

  A Run that is cut off goes on, and `:run_restarted` says so. `reason` is `:run_crashed` if
  only its own process broke, `:thread_restarted` if that of the line did or the node, and
  `:session_closed` if the Session was closed in between. `kept` are the calls that were not
  cut off with it, because they had not started yet, or had ended already. `again` are those
  that were, and run again. That is decided when it is written, by what their tools say then.

  `:session_closed` is written when a Session is closed that has something left to do. So
  what comes next is no crash.

  `:plugins_changed` says which plugins a Session has, see `Shifu.add_plugin/3`.
  `plugins` are all of them as `{module, options}`, in order. `tools` and `forks` are
  the options of that name of `Shifu.start_session/1`. `given` is what the application
  has given the last time it gave `:plugins`, as a map with these three keys, or `nil`
  if it never did.

  `:fork_started` is the first entry of each fork, and `:thread_rewound` is written by a
  rewind. `from` is the position that the line goes on from. The entries of a line are
  those on its path, which is found by going back from its last entry. `rewind_id` is
  what the application sends a rewind under, `nil` otherwise.

  `:fork_reported` is what the fork of that name has concluded with, each time it is idle
  after it had something to do. `calls` are those that wait for that, on the line it was
  opened from. Their outcomes are written after that, on that line. If there are none, that
  line gets a copy, and `at` is the position of the original. All of them carry the IDs of the
  background calls lost since the fork's last Run began in `meta.lost`. The kernel marks each of these
  lost calls with `meta.restarted` in its `:call_finished` entry.

  `:fork_closed` is the last entry of a fork, which can't go on after that. The forks below it
  are closed before it, each with an entry of its own. `reason` is `:closed` if nobody wants it
  any more, `:rewound` if the line it was opened from has gone back to before that, and
  `{:failed, reason}` if it kept breaking. Those below have the same reason, or `:closed` if it
  broke. `calls` are those that still waited for it. A fork that was never opened has none. The
  `:call_finished` of its call has `opened: false` in its `meta`, and the fork counts as closed,
  also if its `:fork_started` is written later than that.

  Only the kernel writes these five and the two ends of a Run, and no plugin is asked about them.
  Only the kernel can write a `:call_awaited` entry, in response to an application's
  request, which plugins can deny.

  Each entry has `meta` as well, a map for what isn't part of the content, such as
  the channel an input comes from. The kernel stores it and never interprets it, and
  plugins may change it. What the kernel writes by itself has an empty one.

  ## Positions

  Each line counts its own entries. `line` and `number` together are the position of an
  entry, `{"main", 6}`, see `position/1`. Whatever points to an entry is a position:
  a call is identified by that of its `:call_requested` entry, and `source`, `beside`
  and `from` hold them too. `{"main", 0}` is an empty start.

  Within one line, a higher number is later. Between two lines there is no order, unless
  one goes on from the other: see `Shifu.Session.later?/3`.

  ## IDs and sources

  The IDs an application sends (`input_id`, `stop_id`, `entry_id`) let it send
  the same thing again without writing it twice. They are `nil` on entries that
  a plugin proposes, which are never sent again.

  The ID of a call that the application starts is in its `source`, `{:app, id}`. That of
  a tool that a model asked for is `{position, index}`: the entry with the answer, and
  which of its tools it is, from 1.

  `source`, `by` and `beside` say where an entry comes from. The kernel fills
  in `by`, `beside` and the `source` a plugin leaves out, so a plugin can't
  pass its own entry off as the application's. `by` is `:app`, a plugin, or the name of
  a tool, which is a string. A plugin is its module, or `{module, alias}` if it is
  configured with an alias, see `t:Shifu.Plugin.id/0`.

  `background` says whether a call is in the background from the start. Before it is
  written it may be `nil`, for whatever the tool says. The kernel fills that in, so on
  the Tape it is `true` or `false`, and with `true` a `:call_deferred` entry comes right
  after it.

  ## Values the kernel writes

  A tool returns `:ok`, `:error` or `:unknown` with a value of its own. These come
  from the kernel:

  | outcome | value | what happened |
  | --- | --- | --- |
  | `:error` | `{:exit, text}` | the function or its process broke |
  | `:error` | `:timeout` | it took too long and was killed |
  | `:error` | `{:plugin_crashed, plugin}` | the process of the plugin that brings the tool broke, and the call ended with it |
  | `:error` | `{:invalid_output, errors, returned}` | it returned something its schema doesn't allow |
  | `:unknown` | `:lost` | it was cut off by a crash or a restart, and nobody saw how it ended |
  | `:unknown` | `:restarted` | the same, for a call in the background |
  | `:unknown` | `{:denied, reason}` | a plugin denied what the tool says about it |
  | `:unknown` | `{:plugin_crashed, plugin}` | a plugin broke on that with every try |
  | `:cancelled` | `nil` | it was stopped |
  | `:denied` | `:not_registered` | no tool has that name |
  | `:denied` | `{:invalid_args, errors}` | the arguments don't match the schema |
  | `:denied` | the reason of a plugin | the plugin denied the call |
  | `:result_denied` | `%{was: :ok \| :error, reason: reason}` | a plugin denied the result, which is not written. If it broke on it with every try, the reason is `{:plugin_crashed, plugin}` |

  ## Calls without an outcome

  A call that the Run waits for may have no `:call_finished`: nobody was there to write it
  when the line or the node broke. Such a call ends with the next `:run_restarted`, or with
  the `:run_finished` of its Run. It is `:unknown` then, or `:cancelled` if it was being
  stopped. One that `:run_restarted` names in `kept` or `again` doesn't end with that, nor
  does a fork. The Session knows all of that, see `Shifu.Plugin.lost_calls/2`, and
  `Shifu.call_state/2` says how one call is.
  """

  use TypedStructor

  alias Shifu.Kernel.Options

  @meta [meta: [type: {:custom, Options, :map, []}, default: %{}]]
  @sent [entry_id: [type: :any, default: nil]] ++ @meta

  @input_schema Options.schema!([source: [type: :any, default: "user"]] ++ @meta)
  @call_schema Options.schema!(
                 source: [type: :any, default: nil],
                 background: [type: {:in, [nil, true, false]}, default: nil]
               )
  @assigns_schema Options.schema!(@sent)
  @custom_schema Options.schema!([version: [type: :integer, default: 1]] ++ @sent)
  @reported_schema Options.schema!(
                     [
                       calls: [type: {:list, :any}, default: []],
                       at: [type: :any, default: nil]
                     ] ++ @meta
                   )

  @types [
    :run_started,
    :run_restarted,
    :run_finished,
    :input_received,
    :call_requested,
    :call_deferred,
    :call_awaited,
    :call_finished,
    :stop_requested,
    :assigns_changed,
    :custom_recorded,
    :plugins_changed,
    :fork_started,
    :thread_rewound,
    :fork_reported,
    :fork_closed,
    :session_closed
  ]

  @statuses [:completed, :cancelled, :failed, :crashed]
  @outcomes [:ok, :error, :denied, :result_denied, :cancelled, :unknown]

  # The format of `data` for every type but `:custom_recorded`. The format of
  # `Shifu.Kernel.Snapshot` goes up with it: entries before one aren't read again.
  @version 2

  typed_structor do
    field :line, line()
    field :number, line_number()
    field :written_at, DateTime.t()
    field :type, type(), enforce: true
    field :version, pos_integer(), default: @version
    field :data, map(), default: %{}
  end

  @typedoc "The name of a line: `\"main\"`, or that of a fork."
  @type line :: String.t()

  @typedoc "A place in a line."
  @type line_number :: pos_integer()

  @typedoc "A place on the Tape."
  @type position :: {line(), line_number()}

  @typedoc "Where a line goes on from: a position, or `{\"main\", 0}` for an empty start."
  @type from :: {line(), non_neg_integer()}

  @typedoc "The position of the call's `:call_requested` entry."
  @type call_id :: position()

  @type type ::
          :run_started
          | :run_restarted
          | :run_finished
          | :input_received
          | :call_requested
          | :call_deferred
          | :call_awaited
          | :call_finished
          | :stop_requested
          | :assigns_changed
          | :custom_recorded
          | :plugins_changed
          | :fork_started
          | :thread_rewound
          | :fork_reported
          | :fork_closed
          | :session_closed

  @typedoc """
  How a call ended.

    * `:ok` - it succeeded
    * `:error` - it failed. Part of it may be done.
    * `:denied` - it never started
    * `:result_denied` - it ran, but a plugin denied its result
    * `:cancelled` - it was stopped. Part of it may be done, and what it started
      outside of its process may go on.
    * `:unknown` - nobody can tell whether it was done
  """
  @type outcome :: :ok | :error | :denied | :result_denied | :cancelled | :unknown

  @typedoc "What a Run is opened for: to ask the model, or only for calls."
  @type kind :: :model | :call

  @typedoc "How a Run ended, see above."
  @type status :: :completed | :cancelled | :failed | :crashed

  @typedoc "What a Run was cut off by, see above."
  @type cut_off :: :run_crashed | :thread_restarted | :session_closed

  @typedoc "What a stop applies to: the open Run, or one call."
  @type target :: :run | call_id()

  @doc "Whether a term is a position, for guards."
  defguard is_position(term)
           when is_tuple(term) and tuple_size(term) == 2 and is_binary(elem(term, 0)) and
                  is_integer(elem(term, 1)) and elem(term, 1) > 0

  @doc "Whether a term is a position or `{\"main\", 0}`, a blank start, for guards."
  defguard is_from(term) when is_position(term) or term == {"main", 0}

  @doc """
  Where an entry is on the Tape. Only one that is written has a position.

      iex> Shifu.Entry.position(%{Shifu.Entry.input_received("m1", "hi") | line: "main", number: 3})
      {"main", 3}
  """
  @spec position(t()) :: position()
  def position(%__MODULE__{line: line, number: number}) when is_integer(number),
    do: {line, number}

  @doc "All entry types."
  @spec types() :: [type()]
  def types, do: @types

  @doc """
  Something the user or another system sent to the Session.

  ## Options

    * `:source` - where it comes from, `"user"` by default, or a plugin, see
      `t:Shifu.Plugin.id/0`
    * `:meta` - see above
  """
  @spec input_received(term(), term(), source: term(), meta: map()) :: t()
  def input_received(input_id, content, opts \\ []) do
    opts = Options.validate!(opts, @input_schema)
    data = %{input_id: input_id, source: opts[:source], content: content, meta: opts[:meta]}
    new(:input_received, data)
  end

  @doc """
  The intent to run a call.

  ## Options

    * `:source` - what asked for it
    * `:background` - `true` to have it in the background from the start, `false` to have
      the Run wait for it. Without it, that is up to the tool.

  Every other option ends up in `meta`.

      iex> entry = Shifu.Entry.call_requested("lint", %{path: "lib"}, source: {{"main", 3}, 1}, wake: false)
      iex> entry.data
      %{
        tool: "lint",
        args: %{path: "lib"},
        background: nil,
        source: {{"main", 3}, 1},
        meta: %{wake: false}
      }
  """
  @spec call_requested(String.t(), term(), keyword()) :: t()
  def call_requested(tool, args, opts \\ []) when is_binary(tool) do
    {own, meta} = Keyword.split(opts, [:source, :background])
    own = Options.validate!(own, @call_schema)

    new(:call_requested, %{
      tool: tool,
      args: args,
      background: own[:background],
      source: own[:source],
      meta: Map.new(meta)
    })
  end

  @doc """
  Moves a call to the background, where it belongs to the Session and no longer
  to a Run.
  """
  @spec call_deferred(call_id(), map()) :: t()
  def call_deferred(call_id, meta \\ %{}) when is_map(meta),
    do: new(:call_deferred, %{call_id: call_id, meta: meta})

  @doc "The kernel takes a background call back into the foreground Run."
  @spec call_awaited(call_id(), map()) :: t()
  def call_awaited(call_id, meta \\ %{}) when is_map(meta),
    do: new(:call_awaited, %{call_id: call_id, meta: meta})

  @doc "The one outcome of a call."
  @spec call_finished(call_id(), outcome(), term(), map()) :: t()
  def call_finished(call_id, outcome, value, meta \\ %{})
      when outcome in @outcomes and is_map(meta),
      do: new(:call_finished, %{call_id: call_id, outcome: outcome, value: value, meta: meta})

  @doc "A request to stop the open Run or one call."
  @spec stop_requested(target(), term(), map()) :: t()
  def stop_requested(target, stop_id \\ nil, meta \\ %{})
      when (target == :run or is_position(target)) and is_map(meta),
      do: new(:stop_requested, %{stop_id: stop_id, target: target, meta: meta})

  @doc "The start of a Run. `fresh?` says whether the line was idle before."
  @spec run_started(kind(), boolean(), map()) :: t()
  def run_started(kind, fresh?, meta \\ %{})
      when kind in [:model, :call] and is_boolean(fresh?) and is_map(meta),
      do: new(:run_started, %{kind: kind, fresh: fresh?, meta: meta})

  @doc """
  The Run that started at that position goes on after it was cut off. `kept` are the calls
  of it that were not, and `again` those that were and run again.
  """
  @spec run_restarted(position(), cut_off(), [call_id()], [call_id()], map()) :: t()
  def run_restarted(run, reason, kept \\ [], again \\ [], meta \\ %{})
      when is_position(run) and is_list(kept) and is_list(again) and is_map(meta) and
             reason in [:run_crashed, :thread_restarted, :session_closed],
      do: new(:run_restarted, %{run: run, reason: reason, kept: kept, again: again, meta: meta})

  @doc "The end of the Run that started at that position."
  @spec run_finished(position(), status(), term(), map()) :: t()
  def run_finished(run, status, reason \\ nil, meta \\ %{})
      when is_position(run) and status in @statuses and is_map(meta),
      do: new(:run_finished, %{run: run, status: status, reason: reason, meta: meta})

  @doc "The Session was closed while something was left to do."
  @spec session_closed(map()) :: t()
  def session_closed(meta \\ %{}) when is_map(meta), do: new(:session_closed, %{meta: meta})

  @doc """
  New values for `assigns` of the Session, which the kernel puts in there.

  What isn't named stays as it is.

  ## Options

    * `:entry_id` - the ID the application sends it under
    * `:meta` - see above

      iex> Shifu.Entry.assigns_changed(%{title: "Fix the build", mode: :plan}).data.assigns
      %{title: "Fix the build", mode: :plan}
  """
  @spec assigns_changed(Enumerable.t(), keyword()) :: t()
  def assigns_changed(assigns, opts \\ []) do
    opts = Options.validate!(opts, @assigns_schema)

    new(:assigns_changed, %{
      entry_id: opts[:entry_id],
      by: nil,
      assigns: Map.new(assigns),
      beside: nil,
      meta: opts[:meta]
    })
  end

  @doc """
  A record that only plugins and the application understand.

  ## Options

    * `:entry_id` - the ID the application sends it under
    * `:version` - format of `data`, 1 by default
    * `:meta` - see above
  """
  @spec custom_recorded(String.t(), term(), keyword()) :: t()
  def custom_recorded(name, data, opts \\ []) when is_binary(name) do
    opts = Options.validate!(opts, @custom_schema)

    entry =
      new(:custom_recorded, %{
        entry_id: opts[:entry_id],
        by: nil,
        name: name,
        data: data,
        beside: nil,
        meta: opts[:meta]
      })

    %{entry | version: opts[:version]}
  end

  @doc false
  # The list of plugins, which only the kernel writes.
  @spec plugins_changed(Shifu.Kernel.PluginList.t()) :: t()
  def plugins_changed(list), do: new(:plugins_changed, Map.put(list, :meta, %{}))

  @doc false
  # A call that opens a fork, which only the kernel writes. `:fork` in its data tells
  # it from a call of a tool that happens to be called "fork". It is `:continue` for one that
  # gives a fork more to do, and `:close` for one that closes it.
  @spec fork_requested(map(), keyword()) :: t()
  def fork_requested(args, opts) do
    call = call_requested("fork", args, opts)
    %{call | data: Map.put(call.data, :fork, true)}
  end

  @doc false
  # Where a fork goes on from. Like the next three, only the kernel writes it.
  @spec fork_started(from()) :: t()
  def fork_started(from), do: new(:fork_started, %{from: from, meta: %{}})

  @doc false
  @spec thread_rewound(from(), term(), map()) :: t()
  def thread_rewound(from, rewind_id, meta \\ %{}),
    do: new(:thread_rewound, %{from: from, rewind_id: rewind_id, meta: meta})

  @doc false
  # `calls` wait for it. Without any, `at` is where the original is, `nil` if this is that.
  @spec fork_reported(line(), outcome(), term(), calls: [call_id()], at: position(), meta: map()) ::
          t()
  def fork_reported(fork, outcome, value, opts \\ []) do
    opts = Options.validate!(opts, @reported_schema)
    new(:fork_reported, Map.merge(%{fork: fork, outcome: outcome, value: value}, Map.new(opts)))
  end

  @doc false
  @spec fork_closed(:closed | :rewound | {:failed, term()}, [call_id()]) :: t()
  def fork_closed(reason, calls \\ []),
    do: new(:fork_closed, %{reason: reason, calls: calls, meta: %{}})

  @doc """
  Whether `data` has a format that this version of Shifu knows.

  The kernel can't tell for a `:custom_recorded` entry, whose format belongs to whoever writes
  it. So that is always `true`.

      iex> entry = Shifu.Entry.input_received("m1", "hi")
      iex> Shifu.Entry.known_version?(entry)
      true
      iex> Shifu.Entry.known_version?(%{entry | version: 1})
      false
  """
  @spec known_version?(t()) :: boolean()
  def known_version?(%__MODULE__{type: :custom_recorded}), do: true
  def known_version?(%__MODULE__{version: version}), do: version == @version

  @doc """
  The entry as it is written at `position`.

  Whatever a plugin put into `line`, `number` or `written_at` is replaced.
  """
  @spec put_position(t(), position(), DateTime.t()) :: t()
  def put_position(%__MODULE__{} = entry, {line, number} = position, %DateTime{} = written_at)
      when is_position(position),
      do: %{entry | line: line, number: number, written_at: written_at}

  defp new(type, data), do: %__MODULE__{type: type, data: data}
end
