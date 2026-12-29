defmodule Shifu.Entry do
  @moduledoc """
  One record of a Tape.

  The same struct is used before and after writing. `position` is `nil` until
  the kernel has written the entry, so only an entry with a position is a fact.
  `nil` sorts after every number in Elixir: never compare a position that may
  still be `nil`.

  ## Fields

    * `position` - place on the Tape, from 1. Filled in by the kernel.
    * `number` - place in its line, from 1. The kernel fills it in when it writes or
      reads the entry, it isn't on the Tape.
    * `branch` - the line it is on, `nil` for the main line, else its name, such as
      `"21"` or `"21/25"`.
    * `written_at` - when it was written. Filled in by the kernel.
    * `type` - one of the ten types below.
    * `version` - format of `data`. For `:custom` it belongs to whoever writes
      the entry, and the kernel takes any. For the other types it belongs to the
      kernel, which knows one for each, see `known_version?/1`.
    * `data` - the content, a map. Its keys are fixed for each type, see below. A
      `:custom` entry has a `data` of its own in there, which may be anything.

  ## Types

  | type | data |
  | --- | --- |
  | `:input_received` | `input_id`, `content` |
  | `:call_requested` | `tool`, `args`, `background`, `source`, and `fork` if it opens a branch |
  | `:call_deferred` | `call_id` |
  | `:call_finished` | `call_id`, `outcome`, `value` |
  | `:stop_requested` | `stop_id`, `target` |
  | `:run_finished` | `reason` |
  | `:assigned` | `entry_id`, `by`, `assigns`, `beside` |
  | `:custom` | `entry_id`, `by`, `name`, `data`, `beside` |
  | `:configured` | `plugins`, `tools`, `branches`, `given` |
  | `:branched` | `from`, `branch_id` |

  `:branched` says where its line goes on from: `from` is a position of the Tape, or 0
  for an empty start. The entries of a line are those on its path, which is found by
  going back from its last entry. `branch_id` is what the application sends a rewind
  under, `nil` otherwise. Only the kernel writes it, and no plugin is asked about it.

  ## Positions and numbers

  The Tape has one order, `position`, which all lines share. Appending, subscribing and
  snapshots go by it. Each line also counts its own `number`, and whatever points
  from one entry or the Session to another, such as `call_id`, `source` and
  `run.started_at`, is such a number. Without a `:branched` entry both are the same.
  A plugin that keeps a note of an entry keeps its `number`.

  `:configured` says which plugins a Session has, see `Shifu.add_plugin/3`. Only the
  kernel writes it, and no plugin is asked about it. `plugins` are all of them as
  `{module, options}`, in order. `tools` and `branches` are the options of that name of
  `Shifu.start_session/1`. `given` is what the application has given the last time it
  gave `:plugins`, as a map with these three keys, or `nil` if it never did.

  Each of them has `meta` as well, a map for what isn't part of the content, such as
  the channel an input comes from. The kernel stores it and never interprets it, and
  plugins may change it. What the kernel writes by itself has an empty one.

  A call is identified by the number of its `:call_requested` entry.

  The IDs an application sends (`input_id`, `stop_id`, `entry_id`) let it send
  the same thing again without writing it twice. They are `nil` on entries that
  a plugin proposes, which are never sent again.

  The ID of a call that the application starts is in its `source`, `{:app, id}`.

  `source`, `by` and `beside` say where an entry comes from. The kernel fills
  in `by`, `beside` and the `source` a plugin leaves out, so a plugin can't
  pass its own entry off as the application's. `by` is `:app`, a plugin, or the name of
  a tool, which is a string. A plugin is its module, or `{module, alias}` if it is
  configured with an alias, see `t:Shifu.Plugin.id/0`.

  `background` says whether a call is in the background from the start. Before it is
  written it may be `nil`, for whatever the tool says. The kernel fills that in, so on
  the Tape it is `true` or `false`, and with `true` a `:call_deferred` entry comes right
  after it. Calls that were written before there was this key don't have it.

  ## Values the kernel writes

  A tool returns `:ok`, `:error` or `:unknown` with a value of its own. These come
  from the kernel:

  | outcome | value | what happened |
  | --- | --- | --- |
  | `:error` | `{:exit, text}` | the function or its process broke |
  | `:error` | `:timeout` | it took too long and was killed |
  | `:error` | `{:invalid_output, errors, returned}` | it returned something its schema doesn't allow |
  | `:unknown` | `:lost` | the process is gone, and nobody saw how it ended |
  | `:unknown` | `{:denied, reason}` | a plugin denied what the tool says about it |
  | `:unknown` | `{:plugin_crashed, plugin}` | a plugin broke on that, then the call was stopped |
  | `:cancelled` | `nil` | it was stopped |
  | `:denied` | `:not_registered` | no tool has that name |
  | `:denied` | `{:invalid_args, errors}` | the arguments don't match the schema |
  | `:denied` | the reason of a plugin | the plugin denied the call |
  | `:result_denied` | `%{was: :ok \| :error, reason: reason}` | a plugin denied the result, which is not written |
  """

  use TypedStructor

  @types [
    :input_received,
    :call_requested,
    :call_deferred,
    :call_finished,
    :stop_requested,
    :run_finished,
    :assigned,
    :custom,
    :configured,
    :branched
  ]

  @outcomes [:ok, :error, :denied, :result_denied, :cancelled, :unknown]

  # The format of `data` for every type but `:custom`. The format of
  # `Shifu.Kernel.Snapshot` goes up with it: entries before one aren't read again.
  @version 1
  # A version of its own for the types that came later, so that a Shifu that doesn't
  # know them refuses the Tape instead of breaking on it.
  @later_types [:configured, :branched]
  @later_version 2

  typed_structor do
    field :position, position()
    field :number, line_number()
    field :branch, branch()
    field :written_at, DateTime.t()
    field :type, type(), enforce: true
    field :version, pos_integer(), default: @version
    field :data, map(), default: %{}
  end

  @typedoc "A place on the Tape."
  @type position :: pos_integer()

  @typedoc "A place in a line."
  @type line_number :: pos_integer()

  @typedoc "The name of a line, `nil` for the main one."
  @type branch :: String.t() | nil

  @typedoc "The number of the call's `:call_requested` entry."
  @type call_id :: line_number()

  @type type ::
          :input_received
          | :call_requested
          | :call_deferred
          | :call_finished
          | :stop_requested
          | :run_finished
          | :assigned
          | :custom
          | :configured
          | :branched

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

  @typedoc "What a stop applies to: the open Run, or one call."
  @type target :: :run | call_id()

  @doc "All entry types."
  @spec types() :: [type()]
  def types, do: @types

  @doc "Something the user or another system sent to the Session."
  @spec input_received(term(), term(), map()) :: t()
  def input_received(input_id, content, meta \\ %{}) when is_map(meta),
    do: new(:input_received, %{input_id: input_id, content: content, meta: meta})

  @doc """
  The intent to run a call.

  ## Options

    * `:source` - what asked for it
    * `:background` - `true` to have it in the background from the start, `false` to have
      the Run wait for it. Without it, that is up to the tool.

  Every other option ends up in `meta`.

      iex> entry = Shifu.Entry.call_requested("lint", %{path: "lib"}, source: {3, 1}, wake: false)
      iex> entry.data
      %{
        tool: "lint",
        args: %{path: "lib"},
        background: nil,
        source: {3, 1},
        meta: %{wake: false}
      }
  """
  @spec call_requested(String.t(), term(), keyword()) :: t()
  def call_requested(tool, args, opts \\ []) when is_binary(tool) do
    {own, meta} = Keyword.split(opts, [:source, :background])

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

  @doc "The one outcome of a call."
  @spec call_finished(call_id(), outcome(), term(), map()) :: t()
  def call_finished(call_id, outcome, value, meta \\ %{})
      when outcome in @outcomes and is_map(meta),
      do: new(:call_finished, %{call_id: call_id, outcome: outcome, value: value, meta: meta})

  @doc "A request to stop the open Run or one call."
  @spec stop_requested(target(), term(), map()) :: t()
  def stop_requested(target, stop_id \\ nil, meta \\ %{})
      when (target == :run or (is_integer(target) and target > 0)) and is_map(meta),
      do: new(:stop_requested, %{stop_id: stop_id, target: target, meta: meta})

  @doc "The end of a Run."
  @spec run_finished(term(), map()) :: t()
  def run_finished(reason, meta \\ %{}) when is_map(meta),
    do: new(:run_finished, %{reason: reason, meta: meta})

  @doc """
  New values for `assigns` of the Session, which the kernel puts in there.

  What isn't named stays as it is.

  ## Options

    * `:entry_id` - the ID the application sends it under
    * `:meta` - see above

      iex> Shifu.Entry.assigned(%{title: "Fix the build", mode: :plan}).data.assigns
      %{title: "Fix the build", mode: :plan}
  """
  @spec assigned(Enumerable.t(), keyword()) :: t()
  def assigned(assigns, opts \\ []) do
    new(:assigned, %{
      entry_id: opts[:entry_id],
      by: nil,
      assigns: Map.new(assigns),
      beside: nil,
      meta: Keyword.get(opts, :meta, %{})
    })
  end

  @doc """
  A record that only plugins and the application understand.

  ## Options

    * `:entry_id` - the ID the application sends it under
    * `:version` - format of `data`, 1 by default
    * `:meta` - see above
  """
  @spec custom(String.t(), term(), keyword()) :: t()
  def custom(name, data, opts \\ []) when is_binary(name) do
    entry =
      new(:custom, %{
        entry_id: opts[:entry_id],
        by: nil,
        name: name,
        data: data,
        beside: nil,
        meta: Keyword.get(opts, :meta, %{})
      })

    %{entry | version: Keyword.get(opts, :version, 1)}
  end

  @doc false
  # The list of plugins, which only the kernel writes.
  @spec configured(Shifu.Kernel.PluginList.t()) :: t()
  def configured(list),
    do: %{new(:configured, Map.put(list, :meta, %{})) | version: @later_version}

  @doc false
  # A call that opens a branch, which only the kernel writes. `:fork` in its data tells
  # it from a call of a tool that happens to be called "fork".
  @spec fork_requested(map(), keyword()) :: t()
  def fork_requested(args, opts) do
    call = call_requested("fork", args, opts)
    %{call | data: Map.put(call.data, :fork, true)}
  end

  @doc false
  # The stop of a rewind, which covers the calls in the background, too.
  @spec stop_all() :: t()
  def stop_all do
    stop = stop_requested(:run, nil)
    %{stop | data: Map.put(stop.data, :all, true)}
  end

  @doc false
  # The stop of a Run that fails because a plugin broke with every try.
  @spec stop_failed(Shifu.Plugin.id()) :: t()
  def stop_failed(plugin) do
    stop = stop_requested(:run, nil)
    %{stop | data: Map.put(stop.data, :failed, plugin)}
  end

  @doc false
  # Where a line goes on from, which only the kernel writes.
  @spec branched(non_neg_integer(), term(), map()) :: t()
  def branched(from, branch_id, meta \\ %{}) do
    data = %{from: from, branch_id: branch_id, meta: meta}
    %{new(:branched, data) | version: @later_version}
  end

  @doc """
  Whether `data` has a format that this version of Shifu knows.

  The kernel can't tell for a `:custom` entry, whose format belongs to whoever writes
  it. So that is always `true`.

      iex> entry = Shifu.Entry.input_received("m1", "hi")
      iex> Shifu.Entry.known_version?(entry)
      true
      iex> Shifu.Entry.known_version?(%{entry | version: 2})
      false
  """
  @spec known_version?(t()) :: boolean()
  def known_version?(%__MODULE__{type: :custom}), do: true

  def known_version?(%__MODULE__{type: type, version: version}) when type in @later_types,
    do: version == @later_version

  def known_version?(%__MODULE__{version: version}), do: version == @version

  @doc """
  The entry as it is written at `position`.

  Whatever a plugin put into `position` or `written_at` is replaced.
  """
  @spec put_position(t(), position(), DateTime.t()) :: t()
  def put_position(%__MODULE__{} = entry, position, %DateTime{} = written_at)
      when is_integer(position) and position > 0,
      do: %{entry | position: position, written_at: written_at}

  defp new(type, data), do: %__MODULE__{type: type, data: data}
end
