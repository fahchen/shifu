defmodule Shifu.Held do
  @moduledoc """
  Keeps the functions and pids of a test, so that the options of its plugins hold
  only names of them: those go onto the Tape.

  `name/1` replaces each anonymous function with a named one, `&Shifu.Held."17"/2`,
  which calls the one that is kept, and each pid with `{:via, Shifu.Held, 18}`, a
  name a `GenServer` can be called by. Equal values get the same name, so a Session
  that is started again is given the same list.
  """

  @doc "Starts the process that keeps them, once for all tests."
  @spec start() :: :ok
  def start do
    table = fn -> :ets.new(__MODULE__, [:named_table, :public]) end
    {:ok, _pid} = Agent.start(table, name: __MODULE__)
    :ok
  end

  @doc "`term` with names in place of its anonymous functions and pids."
  @spec name(term()) :: term()
  def name(fun) when is_function(fun) do
    case :erlang.fun_info(fun, :type) do
      {:type, :external} -> fun
      {:type, :local} -> named(fun)
    end
  end

  def name(pid) when is_pid(pid), do: {:via, __MODULE__, keep(pid)}
  def name([head | tail]), do: [name(head) | name(tail)]
  def name(%_module{} = struct), do: struct
  def name(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, name(value)} end)
  def name(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> name() |> List.to_tuple()
  def name(other), do: other

  @doc "The pid behind a name, for who sends it a message."
  @spec pid(pid() | {:via, module(), pos_integer()}) :: pid()
  def pid({:via, __MODULE__, number}), do: fetch(number)
  def pid(pid) when is_pid(pid), do: pid

  @doc false
  # What `GenServer` asks of the module of a `:via` name.
  @spec whereis_name(pos_integer()) :: pid()
  def whereis_name(number), do: fetch(number)

  # Calls of the named functions.
  @doc false
  def unquote(:"$handle_undefined_function")(name, args),
    do: name |> Atom.to_string() |> String.to_integer() |> fetch() |> apply(args)

  defp named(fun) do
    {:arity, arity} = :erlang.fun_info(fun, :arity)
    # One atom for each number, which is bounded.
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    Function.capture(__MODULE__, :"#{keep(fun)}", arity)
  end

  # Numbers come around again, as each name is an atom and an export that stay for
  # good, and a run that is repeated would fill the VM with them. Far more than the
  # tests that run at one time keep.
  @numbers 40_000

  # An equal value gets its number again only while that is far from being given to
  # another one.
  defp keep(value) do
    last = :ets.update_counter(__MODULE__, :last, {2, 0}, {:last, 0})

    case :ets.lookup(__MODULE__, {:value, value}) do
      [{_key, count}] when last - count < div(@numbers, 2) -> number(count)
      _none_or_old -> keep_new(value)
    end
  end

  # The number can be looked up before anybody learns of it.
  defp keep_new(value) do
    count = :ets.update_counter(__MODULE__, :last, {2, 1}, {:last, 0})
    number = number(count)

    true = :ets.insert(__MODULE__, [{number, value, count}, {{:value, value}, count}])
    number
  end

  defp number(count), do: rem(count, @numbers) + 1

  defp fetch(number), do: :ets.lookup_element(__MODULE__, number, 2)
end
