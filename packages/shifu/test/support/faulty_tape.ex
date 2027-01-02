defmodule Shifu.FaultyTape do
  @moduledoc """
  A Tape that breaks on demand.

  Its options are those of the adapter that does the work, `Shifu.Tape.Memory`
  or the one given as `:adapter`, and `:faults`, a process started with
  `start_link/1`. Each fault but that of `break_while/4` is used once, by the
  next call of the callback it names:

    * `:error` - answers with an error and does nothing
    * `:exit` - exits like a timeout and does nothing
    * `:lost_answer` - does its work, then exits like a timeout
    * `{:after, function}` - does its work, then runs the function
    * `{:instead, function}` - gets the arguments, and what it returns is the answer
    * a function - gets the arguments and runs before the work is done
  """

  @behaviour Shifu.Tape

  use Agent

  alias Shifu.Tape.Memory

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(_opts), do: Agent.start_link(fn -> [] end)

  @doc "Adds a fault for the next call of `callback`."
  @spec break(pid(), atom(), term()) :: :ok
  def break(faults, callback, fault), do: break_if(faults, callback, fn _args -> true end, fault)

  @doc "Adds a fault for the next call of `callback` with arguments that the function is true for."
  @spec break_if(pid(), atom(), ([term()] -> boolean()), term()) :: :ok
  def break_if(faults, callback, for?, fault),
    do: Agent.update(faults, &Enum.concat(&1, [{callback, for?, fault}]))

  @doc "Adds a fault for each call of `callback` for as long as the function is true."
  @spec break_while(pid(), atom(), (-> boolean()), term()) :: :ok
  def break_while(faults, callback, down?, fault),
    do: break_if(faults, callback, fn _args -> down?.() end, {:stays, fault})

  @doc "Runs the function in the agent, right after it has written that many groups."
  @spec after_group(pid(), pos_integer(), (-> term())) :: :ok
  def after_group(faults, group, fun) do
    for _earlier <- 2..group//1, do: break(faults, :append, {:after, fn -> :ok end})
    break(faults, :append, {:after, fun})
  end

  @impl Shifu.Tape
  def append(id, line, expected, entries, opts),
    do: run(:append, [id, line, expected, entries, opts])

  @impl Shifu.Tape
  def read(id, seen, opts), do: run(:read, [id, seen, opts])

  @impl Shifu.Tape
  def save_snapshot(id, line, snapshot, opts), do: run(:save_snapshot, [id, line, snapshot, opts])

  @impl Shifu.Tape
  def load_snapshot(id, line, at_most, opts), do: run(:load_snapshot, [id, line, at_most, opts])

  @doc "The adapter that does the work, with its own options."
  @spec under(keyword()) :: {module(), keyword()}
  def under(opts),
    do: {Keyword.get(opts, :adapter, Memory), Keyword.drop(opts, [:adapter, :faults])}

  defp run(callback, args) do
    opts = List.last(args)
    {adapter, under} = under(opts)

    case opts |> Keyword.fetch!(:faults) |> take(callback, args) do
      nil ->
        apply(adapter, callback, List.replace_at(args, -1, under))

      :error ->
        {:error, :broken}

      :exit ->
        exit(:timeout)

      :lost_answer ->
        apply(adapter, callback, List.replace_at(args, -1, under))
        exit(:timeout)

      {:after, fun} ->
        result = apply(adapter, callback, List.replace_at(args, -1, under))
        fun.()
        result

      {:instead, fun} ->
        apply(fun, args)

      fun ->
        apply(fun, args)
        apply(adapter, callback, List.replace_at(args, -1, under))
    end
  end

  defp take(faults, callback, args) do
    Agent.get_and_update(faults, fn faults ->
      at = Enum.find_index(faults, &meant?(&1, callback, args))

      case at && List.pop_at(faults, at) do
        nil -> {nil, faults}
        {{_callback, _for, {:stays, fault}}, _others} -> {fault, faults}
        {{_callback, _for, fault}, others} -> {fault, others}
      end
    end)
  end

  defp meant?({name, for?, _fault}, callback, args), do: name == callback and for?.(args)
end
