defmodule Shifu.Examples.Vault.Cache do
  @moduledoc """
  Keeps what a vault said for a while.

  ## Options

    * `:name` - the name of the process. Required.
    * `:read` - how to ask the vault, as `{module, function, args}`. It is called with
      the path after those arguments, and answers `{:ok, value}`,
      `{:error, :not_found}` or `{:error, :unavailable}`. Required.
    * `:ttl` - how many milliseconds a value is good for. A minute by default.
    * `:clock` - says what time it is, in milliseconds, as `{module, function, args}`.
      The monotonic time of the node by default.

  Only values are kept: a path without one is asked for again. A value that is too old
  is not handed out, even while the vault can't be reached.

  The values are secret, so the process doesn't show its state.
  """

  use GenServer

  @schema NimbleOptions.new!(
            name: [type: :any, required: true, redact: true],
            read: [type: :mfa, required: true, redact: true],
            ttl: [type: :non_neg_integer, default: 60_000, redact: true],
            clock: [type: :mfa, default: {System, :monotonic_time, [:millisecond]}, redact: true]
          )

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts = NimbleOptions.validate!(opts, @schema)
    GenServer.start_link(__MODULE__, opts, name: opts[:name])
  end

  @doc "The value for the path, from the cache or the vault."
  @spec fetch(GenServer.server(), String.t()) ::
          {:ok, term()} | {:error, :not_found | :unavailable}
  def fetch(cache, path) do
    GenServer.call(cache, {:fetch, path})
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:sensitive, true)

    {:ok, %{read: opts[:read], ttl: opts[:ttl], clock: opts[:clock], kept: %{}}}
  end

  # ponytail: one read at a time, so a slow vault holds up all paths. Read in tasks if
  # that matters.
  @impl GenServer
  def handle_call({:fetch, path}, _from, state) do
    now = apply_mfa(state.clock, [])

    case state.kept do
      %{^path => {value, until}} when now < until ->
        {:reply, {:ok, value}, state}

      _too_old_or_new ->
        answer = apply_mfa(state.read, [path])
        {:reply, answer, keep(state, path, answer, now)}
    end
  end

  @impl GenServer
  def format_status(status) do
    hidden = %{state: :hidden, message: :hidden, log: []}
    Map.merge(status, Map.take(hidden, Map.keys(status)))
  end

  defp keep(state, path, {:ok, value}, now),
    do: put_in(state.kept[path], {value, now + state.ttl})

  defp keep(state, path, _none, _now), do: %{state | kept: Map.delete(state.kept, path)}

  defp apply_mfa({module, function, args}, more), do: apply(module, function, args ++ more)
end
