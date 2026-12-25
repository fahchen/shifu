defmodule Shifu.BuildService do
  @moduledoc """
  A service for tests that runs builds. The account is its process.

  Whoever watches a build gets `{:build, build, result}`, at once if it is over.
  """

  use GenServer

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil)

  @doc "Starts a build, or finds the one that was started with the same key."
  @spec start(pid(), String.t(), String.t()) :: {:ok, pos_integer()} | {:error, term()}
  def start(account, branch, key), do: GenServer.call(account, {:start, branch, key})

  @doc "The build that was started with that key."
  @spec find(pid(), String.t()) :: pos_integer() | nil
  def find(account, key), do: GenServer.call(account, {:find, key})

  @doc "Has the calling process hear of the result."
  @spec watch(pid(), pos_integer()) :: :ok
  def watch(account, build), do: GenServer.call(account, {:watch, build})

  @doc "Stops a build. Does nothing if it is over."
  @spec stop(pid(), pos_integer()) :: :ok
  def stop(account, build), do: finish(account, build, "stopped")

  @doc "What the test decides: a build is over."
  @spec finish(pid(), pos_integer(), String.t()) :: :ok
  def finish(account, build, result), do: GenServer.call(account, {:finish, build, result})

  @doc """
  The next build starts, and then `fun` returns the answer. With
  `{:error, :refused}` there is none.
  """
  @spec after_start(pid(), (-> term())) :: :ok
  def after_start(account, fun), do: GenServer.call(account, {:after_start, fun})

  @doc "Every build with its branch and its result, `nil` as long as it runs."
  @spec builds(pid()) :: [{String.t(), String.t() | nil}]
  def builds(account), do: GenServer.call(account, :builds)

  @impl GenServer
  def init(nil), do: {:ok, %{builds: %{}, watchers: [], after_start: nil}}

  @impl GenServer
  def handle_call({:start, branch, key}, _from, state) do
    build = by_key(state, key) || map_size(state.builds) + 1
    builds = Map.put_new(state.builds, build, %{key: key, branch: branch, result: nil})

    case if(state.after_start, do: state.after_start.(), else: {:ok, build}) do
      {:error, :refused} = refused -> {:reply, refused, %{state | after_start: nil}}
      answer -> {:reply, answer, %{state | builds: builds, after_start: nil}}
    end
  end

  def handle_call({:find, key}, _from, state), do: {:reply, by_key(state, key), state}

  def handle_call({:watch, build}, {pid, _tag}, state) do
    if result = state.builds[build].result, do: send(pid, {:build, build, result})
    {:reply, :ok, %{state | watchers: [{build, pid} | state.watchers]}}
  end

  def handle_call({:finish, build, result}, _from, state) do
    state = update_in(state.builds[build].result, &(&1 || result))

    for {^build, pid} <- state.watchers,
        do: send(pid, {:build, build, state.builds[build].result})

    {:reply, :ok, state}
  end

  def handle_call({:after_start, fun}, _from, state),
    do: {:reply, :ok, %{state | after_start: fun}}

  def handle_call(:builds, _from, state) do
    builds = for {_number, build} <- Enum.sort(state.builds), do: {build.branch, build.result}
    {:reply, builds, state}
  end

  defp by_key(state, key),
    do: Enum.find_value(state.builds, fn {number, build} -> if build.key == key, do: number end)
end
