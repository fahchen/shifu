defmodule Shifu.Kernel.Callback do
  @moduledoc """
  Runs one callback of a plugin, in the process that calls this.

  Anything but a return with an answer that passes the check is a crash, which says
  what the callback was asked about. That is `call/4`.

  A callback that takes too long, or its process with it, is up to whoever started
  that process with `inside/1`. `job/4` is for one that the process of its plugin runs, see
  `Shifu.Kernel.Plugin.ask/2`.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Execution
  alias Shifu.Kernel.PluginConfig
  alias Shifu.PluginCrash
  alias Shifu.Session

  @typedoc """
  Whether an answer is one that the callback may give, and what the kernel makes of
  it. It is part of the callback: a wrong answer is a crash.

  One that compares the answer with what the callback was asked about takes the arguments
  as well. If it held them itself, the Session would be in every message twice.
  """
  @type check ::
          (answer :: term() -> checked()) | (answer :: term(), args :: [term()] -> checked())
  @type checked :: {:ok, term()} | {:error, reason :: term()}

  @doc """
  Calls a callback, and has `check` look at its answer.

  Processes that it leaves linked are ended.
  """
  @spec call(PluginConfig.t(), atom(), [term()], check()) ::
          {:ok, term()} | {:crash, PluginCrash.t()}
  def call(%PluginConfig{} = plugin, callback, args, check) do
    crash = blame(plugin, callback, args)
    links = links()
    result = run(plugin, args, crash)
    end_left(crash, links() -- links)

    with {:ok, answer} <- result,
         {:error, reason} <- checked(check, answer, args),
         do: {:crash, %{crash | reason: reason}}
  end

  defp checked(check, answer, _args) when is_function(check, 1), do: check.(answer)
  defp checked(check, answer, args), do: check.(answer, args)

  @doc """
  What the process of a plugin runs for `call/4`. A callback that breaks is asked again
  after 0.2, 0.4, 0.8, 1.6 and 3.2 seconds.
  """
  @spec job(PluginConfig.t(), atom(), [term()], check()) :: Execution.job()
  def job(%PluginConfig{} = plugin, callback, args, check) do
    # Only `init` gets the options, among its arguments.
    plugin = %{plugin | opts: []}

    %{
      id: {:callback, make_ref()},
      run: fn _try -> in_a_task(fn -> call(plugin, callback, args, check) end) end,
      timeout: plugin.timeout,
      max_retries: 5,
      retry_delay: 200,
      max_retry_delay: 60_000,
      blame: blame(plugin, callback, args)
    }
  end

  defp in_a_task(fun) do
    case inside(fun) do
      {{:ok, answer}, notices} -> {:ok, answer, notices}
      {{:crash, crash}, notices} -> {:error, crash, notices}
    end
  end

  @doc "The crash of a callback that may yet break, so without the reason."
  @spec blame(PluginConfig.t(), atom(), [term()]) :: PluginCrash.t()
  def blame(%PluginConfig{} = plugin, callback, args) do
    %PluginCrash{
      plugin: PluginConfig.id(plugin),
      callback: callback,
      about: about(args),
      reason: nil
    }
  end

  # For a call that names the tool, because a plugin may break on the calls of one and work
  # with all others.
  defp about([%Session{calls: calls}, %Entry{type: type, data: data}]) do
    case data do
      %{tool: tool} -> {type, tool}
      %{call_id: id} when is_map_key(calls, id) -> {type, calls[id].tool}
      _other -> type
    end
  end

  defp about(_of_no_entry), do: nil

  defp run(plugin, args, crash) do
    {:ok, apply(plugin.module, crash.callback, args)}
  catch
    kind, reason ->
      reason = normalize(kind, reason, __STACKTRACE__)
      {:crash, %{crash | reason: reason, stacktrace: Crash.without_args(__STACKTRACE__)}}
  end

  defp normalize(:error, reason, stacktrace), do: Exception.normalize(:error, reason, stacktrace)
  defp normalize(kind, reason, _stacktrace), do: {kind, Crash.without_args(reason)}

  defp end_left(_crash, []), do: :ok

  # If such a process died later, that would look like the crash of whichever
  # plugin is asked by then.
  defp end_left(crash, links) do
    for link <- links do
      Process.unlink(link)
      Process.exit(link, :kill)
    end

    tell({:left_processes, crash.plugin, crash.callback})
  end

  defp links, do: self() |> Process.info(:links) |> elem(1) |> Enum.filter(&is_pid/1)

  @doc """
  Runs a function that calls callbacks, in a process that is there for that. It returns
  what the function did, and what was told meanwhile, see `tell/1`.
  """
  @spec inside((-> result)) :: {result, [term()]} when result: term()
  def inside(fun) do
    Process.put(__MODULE__, [])
    result = fun.()
    {result, Enum.reverse(Process.get(__MODULE__))}
  end

  @doc "Whether this process runs `inside/1`, so the Session waits for it."
  @spec inside?() :: boolean()
  def inside?, do: Process.get(__MODULE__) != nil

  @doc "Has whoever started the process learn of something. Outside of `inside/1` nobody does."
  @spec tell(term()) :: :ok
  def tell(notice) do
    if inside?(), do: Process.put(__MODULE__, [notice | Process.get(__MODULE__)])
    :ok
  end
end
