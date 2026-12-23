defmodule Shifu.Executor do
  @moduledoc """
  The code behind a call: it asks a model or runs a tool.

  Every callback runs outside the process that owns the Session, so it may take
  its time. Applications and libraries write executors. They are registered by
  name when a Session starts, and only the name is written to the Tape.

      defmodule MyApp.Search do
        @behaviour Shifu.Executor

        @impl Shifu.Executor
        def run(%{query: query}, _context), do: {:ok, MyApp.Index.search(query)}

        # Read only, so it is safe to run again.
        @impl Shifu.Executor
        def recover(_args, _ref, _context), do: :retry
      end

  ## Side effects

  A call may have had side effects even if its result got lost. The kernel
  never runs it again on its own: after a restart it asks `c:recover/3`, and an
  executor that doesn't implement it leaves the call unknown. `:unknown` also
  applies when `c:recover/3` or `c:cancel/2` takes too long or crashes.

  A tool that can bring down the whole node should not answer `:retry`, or it
  runs again after every restart.
  """

  alias Shifu.Executor.Context

  @typedoc "How an executor is registered. The options end up in the context."
  @type spec :: module() | {module(), keyword()}

  @typedoc "What an executor needs to find a call again. Written to the Tape, so plain data."
  @type ref :: term()

  @doc """
  Runs the call.

  `{:running, ref, meta}` moves it to the background: something else goes on
  with the work and reports the result later. The kernel stores `meta` and
  doesn't interpret it.
  """
  @callback run(args :: term(), Context.t()) ::
              {:ok, value :: term()}
              | {:error, reason :: term()}
              | {:running, ref(), meta :: map()}

  @doc """
  Finds out what became of a call whose result is missing.

  `ref` is `nil` unless `c:run/2` returned one that was written to the Tape.
  Return `:retry` only if running the call again is safe, and `:unknown` if
  there is no way to tell, also for a `ref` this version doesn't recognize.
  """
  @callback recover(args :: term(), ref() | nil, Context.t()) ::
              {:ok, value :: term()}
              | {:error, reason :: term()}
              | {:running, ref()}
              | :retry
              | :unknown

  @doc """
  Cancels a call.

  Return `:cancelled` only once it is certain that nothing goes on. A local task
  that is still alive afterwards is killed by the kernel.
  """
  @callback cancel(ref() | nil, Context.t()) :: :cancelled | :unknown

  @optional_callbacks recover: 3, cancel: 2
end
