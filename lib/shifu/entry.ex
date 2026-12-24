defmodule Shifu.Entry do
  @moduledoc """
  One record of a Tape.

  The same struct is used before and after writing. `position` is `nil` until
  the kernel has written the entry, so only an entry with a position is a fact.
  `nil` sorts after every number in Elixir: never compare a position that may
  still be `nil`.

  ## Fields

    * `position` - place on the Tape, from 1. Filled in by the kernel.
    * `at` - when it was written. Filled in by the kernel.
    * `type` - one of the seven types below.
    * `version` - format of `data`. For `:custom` it belongs to whoever writes
      the entry, for the other types to the kernel.
    * `data` - the content, a map with the keys listed below.
    * `mark` - set by the kernel while plugins are asked about the entry, so
      that it can tell the original from the extras next to it. Never written.

  ## Types

  | type | data |
  | --- | --- |
  | `:input_received` | `input_id`, `content` |
  | `:call_requested` | `tool`, `args`, `source`, `meta` |
  | `:call_deferred` | `call_id`, `ref`, `meta` |
  | `:call_finished` | `call_id`, `outcome`, `value` |
  | `:stop_requested` | `stop_id`, `target` |
  | `:run_finished` | `reason` |
  | `:custom` | `entry_id`, `by`, `name`, `data`, `beside` |

  A call is identified by the position of its `:call_requested` entry.

  The IDs an application sends (`input_id`, `stop_id`, `entry_id`) let it send
  the same thing again without writing it twice. They are `nil` on entries that
  a plugin proposes, which are never sent again.

  `source`, `by` and `beside` say where an entry comes from. The kernel fills
  in `by`, `beside` and the `source` a plugin leaves out, so a plugin can't
  pass its own entry off as the application's.

  ## Values the kernel writes

  Most outcomes and values come from a tool or the application. Only the
  kernel finishes a call with one of these outcomes:

    * `:denied` - it never started. The value is the reason of the plugin that
      denied it, `:not_registered` if no tool has that name, or
      `{:invalid_args, errors}` if the arguments don't match its schema.
    * `:result_denied` - it did run, and a plugin denied its result. The value is
      `%{was: :ok | :error, reason: reason}`: how the call ended, and the reason of
      the plugin. The result itself is not written.
  """

  @types [
    :input_received,
    :call_requested,
    :call_deferred,
    :call_finished,
    :stop_requested,
    :run_finished,
    :custom
  ]

  @outcomes [:ok, :error, :denied, :result_denied, :cancelled, :unknown]

  @derive {Inspect, except: [:mark]}
  @enforce_keys [:type]
  defstruct [:position, :at, :type, :mark, version: 1, data: %{}]

  @type position :: pos_integer()

  @typedoc "The position of the call's `:call_requested` entry."
  @type call_id :: position()

  @type type ::
          :input_received
          | :call_requested
          | :call_deferred
          | :call_finished
          | :stop_requested
          | :run_finished
          | :custom

  @typedoc """
  How a call ended.

    * `:ok` - it succeeded
    * `:error` - it ran and failed
    * `:denied` - it never started
    * `:result_denied` - it ran, but a plugin denied its result
    * `:cancelled` - it was stopped, and nothing goes on. Part of it may be done.
    * `:unknown` - nobody could tell whether it was done
  """
  @type outcome :: :ok | :error | :denied | :result_denied | :cancelled | :unknown

  @typedoc "What a stop applies to: the open Run, or one call."
  @type target :: :run | call_id()

  @type t :: %__MODULE__{
          position: position() | nil,
          at: DateTime.t() | nil,
          type: type(),
          version: pos_integer(),
          data: map(),
          mark: reference() | nil
        }

  @doc "All entry types."
  @spec types() :: [type()]
  def types, do: @types

  @doc "Something the user or another system sent to the Session."
  @spec input_received(term(), term()) :: t()
  def input_received(input_id, content),
    do: new(:input_received, %{input_id: input_id, content: content})

  @doc """
  The intent to run a call.

  `:source` says what asked for it. Every other option ends up in `meta`, which
  the kernel stores and never interprets.

      iex> entry = Shifu.Entry.call_requested("lint", %{path: "lib"}, source: {3, 1}, wake: false)
      iex> entry.data
      %{tool: "lint", args: %{path: "lib"}, source: {3, 1}, meta: %{wake: false}}
  """
  @spec call_requested(String.t(), term(), keyword()) :: t()
  def call_requested(tool, args, opts \\ []) when is_binary(tool) do
    {source, meta} = Keyword.pop(opts, :source)

    new(:call_requested, %{tool: tool, args: args, source: source, meta: Map.new(meta)})
  end

  @doc """
  Moves a call to the background, where it belongs to the Session and no longer
  to a Run.

  `ref` is what the tool needs to find the call again after a restart.
  """
  @spec call_deferred(call_id(), term(), map()) :: t()
  def call_deferred(call_id, ref, meta \\ %{}) when is_map(meta),
    do: new(:call_deferred, %{call_id: call_id, ref: ref, meta: meta})

  @doc "The one outcome of a call."
  @spec call_finished(call_id(), outcome(), term()) :: t()
  def call_finished(call_id, outcome, value) when outcome in @outcomes,
    do: new(:call_finished, %{call_id: call_id, outcome: outcome, value: value})

  @doc "A request to stop the open Run or one call."
  @spec stop_requested(target(), term()) :: t()
  def stop_requested(target, stop_id \\ nil)
      when target == :run or (is_integer(target) and target > 0),
      do: new(:stop_requested, %{stop_id: stop_id, target: target})

  @doc "The end of a Run."
  @spec run_finished(term()) :: t()
  def run_finished(reason), do: new(:run_finished, %{reason: reason})

  @doc """
  A record that only plugins and the application understand.

  ## Options

    * `:entry_id` - the ID the application sends it under
    * `:version` - format of `data`, 1 by default
  """
  @spec custom(String.t(), term(), keyword()) :: t()
  def custom(name, data, opts \\ []) when is_binary(name) do
    entry =
      new(:custom, %{
        entry_id: opts[:entry_id],
        by: nil,
        name: name,
        data: data,
        beside: nil
      })

    %{entry | version: Keyword.get(opts, :version, 1)}
  end

  @doc """
  The entry as it is written at `position`.

  Whatever a plugin put into `position`, `at` or `mark` is replaced.
  """
  @spec put_position(t(), position(), DateTime.t()) :: t()
  def put_position(%__MODULE__{} = entry, position, %DateTime{} = at)
      when is_integer(position) and position > 0,
      do: %{entry | position: position, at: at, mark: nil}

  defp new(type, data), do: %__MODULE__{type: type, data: data}
end
