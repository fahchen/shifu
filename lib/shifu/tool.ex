defmodule Shifu.Tool do
  @moduledoc """
  What a call runs. Plugins bring tools, see `c:Shifu.Plugin.init/2`.

      %Shifu.Tool{
        name: "search",
        description: "Searches the documentation.",
        schema: %{
          type: "object",
          properties: %{query: %{type: "string"}},
          required: ["query"]
        },
        run: fn %{"query" => query}, _context -> {:ok, MyApp.Docs.search(query)} end,
        # Read only, so it is safe to run again.
        recover: :retry
      }

  ## Fields

    * `:name` - what calls use, and all that is written to the Tape. Required.
    * `:run` - does the work, see `t:run/0`. Required.
    * `:schema` - a JSON Schema for the arguments. The kernel checks them before a
      call is written. The arguments are JSON then, with strings as keys. A tool
      without a schema is internal: nothing is checked, and models don't get to
      see it.
    * `:description` - what the tool is for, in words for a model
    * `:recover` - finds out what became of a call if `run` can't say, see
      `t:recover/0`. `:unknown` by default.
    * `:cancel` - ends a call that is being stopped, see `t:cancel/0`. Without it
      the outcome is unknown, unless the result is there first.
    * `:drop_on_stop` - whether a stop ends the call at once, whatever it still
      returns. Only for tools without side effects, `false` by default.
    * `:timeout` - how many milliseconds `run` may take, `:infinity` by default

  Functions run outside the process that owns the Session, so they may take their
  time. A Session reads its tools once, when it starts.

  ## Side effects

  A call may have had side effects even if its result got lost. So a call only
  failed if the tool says so with `{:error, reason}`. After a crash, a timeout, an
  answer that is none and `:unknown`, the kernel asks `:recover` once. If that
  can't tell either, the application decides, and the Run waits for that.

  ## Stops

  A call that is being stopped may still finish. Its real result is written if
  it arrives before the call is cancelled: what a tool did is a fact, also after
  a stop.

  Where nobody misses the result, `drop_on_stop: true` says so. The call then ends
  as cancelled together with the stop, and nothing that comes later is written. A
  tool that asks a model should do that, or the answer may ask for more after the
  stop.
  """

  alias Shifu.Tool.Context

  @typedoc "What a tool needs to find a call again. Written to the Tape, so plain data."
  @type ref :: term()

  @typedoc """
  Runs a call.

    * `{:ok, value}` - it is done
    * `{:error, reason}` - it failed for certain
    * `{:background, ref, meta}` - something else goes on with it, and reports the
      result with `Shifu.finish/3`. To go on right here use `Shifu.background/3`.
    * `:unknown` - there is no telling whether it was done, for instance because a
      request got no answer
  """
  @type run ::
          (args :: term(), Context.t() ->
             {:ok, term()} | {:error, term()} | {:background, ref(), map()} | :unknown)

  @typedoc """
  What became of a call.

  `:retry` has it run again and is only for tools where that does no harm. A
  function gets the arguments and the `ref` that `run` returned, if that was
  written. Besides what `run` may return it can answer `{:running, ref}`: it goes
  on where it was before.
  """
  @type recover ::
          :unknown
          | :retry
          | (args :: term(), ref() | nil, Context.t() ->
               {:ok, term()}
               | {:error, term()}
               | {:running, ref()}
               | {:background, ref(), map()}
               | :retry
               | :unknown)

  @typedoc """
  Ends a call. It answers `:cancelled` only if it is certain that nothing goes on.
  A process of the kernel that is still at it is killed afterwards.
  """
  @type cancel :: nil | (ref() | nil, Context.t() -> :cancelled | :unknown)

  @enforce_keys [:name, :run]
  defstruct [
    :name,
    :run,
    :description,
    :schema,
    :cancel,
    recover: :unknown,
    drop_on_stop: false,
    timeout: :infinity
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          run: run(),
          description: String.t() | nil,
          schema: map() | nil,
          recover: recover(),
          cancel: cancel(),
          drop_on_stop: boolean(),
          timeout: timeout()
        }
end
