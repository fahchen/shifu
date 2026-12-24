defmodule Shifu.Tool do
  @moduledoc """
  Executors for tests that do what the functions in their options say.

  The callbacks look for `:run`, `:recover` and `:cancel`. `Shifu.Tool.Plain`
  only implements `run`, and `Shifu.Tool.Model` gives up its result to a stop.
  """

  @behaviour Shifu.Executor

  @impl Shifu.Executor
  def run(args, context), do: context.opts[:run].(args, context)

  @impl Shifu.Executor
  def recover(args, ref, context),
    do:
      Keyword.get(context.opts, :recover, fn _args, _ref, _context -> :unknown end).(
        args,
        ref,
        context
      )

  @impl Shifu.Executor
  def cancel(ref, context),
    do: Keyword.get(context.opts, :cancel, fn _ref, _context -> :unknown end).(ref, context)

  defmodule Plain do
    @moduledoc false
    @behaviour Shifu.Executor

    @impl Shifu.Executor
    def run(args, context), do: context.opts[:run].(args, context)
  end

  defmodule Model do
    @moduledoc false
    @behaviour Shifu.Executor

    @impl Shifu.Executor
    def run(args, context), do: context.opts[:run].(args, context)

    @impl Shifu.Executor
    def drop_on_stop?, do: true
  end
end
