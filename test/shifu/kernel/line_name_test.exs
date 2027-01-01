defmodule Shifu.Kernel.LineNameTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.LineName
  alias Shifu.Plugin

  defp via({:via, LineName, name}), do: name

  defp manages(id, line, keys),
    do: {:ok, _owner} = Registry.register(Shifu.Registry, {:thread, {id, line}}, keys)

  test "the name of a line is that of its thread, and tells the line" do
    id = "#{__MODULE__} #{System.unique_integer()}"
    names = for line <- ["main", "1", "1/2"], name <- [:thread, :own], do: {name, [id, line]}
    whereis = fn {name, args} -> LineName |> apply(name, args) |> GenServer.whereis() end

    for name <- names, do: assert(whereis.(name) == nil)
    {:ok, _owner} = Registry.register(Shifu.Registry, {:thread, id}, nil)
    {:ok, _owner} = Registry.register(Shifu.Registry, {:thread, {id, "1"}}, nil)

    for {name, args} = view <- names do
      assert LineName.line(apply(LineName, name, args)) == List.to_tuple(args)
      assert whereis.(view) == if("1/2" in args, do: nil, else: self())
    end
  end

  test "a name of a line finds its own process, and else that of a line further up" do
    id = "#{__MODULE__} #{System.unique_integer()}"
    name = &Plugin.name(LineName.thread(id, &1), :key)
    own = &Plugin.name(LineName.own(id, &1), :key)
    # What the processes of the forks say: none of their processes has the key.
    for line <- ["1", "1/2", "2", "3", "4"], do: manages(id, line, MapSet.new())
    assert GenServer.whereis(name.("1/2")) == nil
    assert {:badarg, _what} = catch_exit("1" |> name.() |> via() |> LineName.send(:hello))

    main =
      start_supervised!(%{
        id: :main,
        start: {Agent, :start_link, [fn -> :main end, [name: name.("main")]]}
      })

    assert GenServer.whereis(name.("1/2")) == main
    assert GenServer.whereis(own.("1/2")) == nil

    first =
      start_supervised!(%{
        id: :first,
        start: {Agent, :start_link, [fn -> :first end, [name: own.("1")]]}
      })

    assert Agent.get(name.("1/2"), & &1) == :first
    assert Agent.get(name.("main"), & &1) == :main

    assert "1" |> name.() |> via() |> LineName.send(:hello) == first
    :ok = stop_supervised!(:first)
    assert GenServer.whereis(name.("1")) == main

    # Taken by one that found none.
    :ok = stop_supervised!(:main)

    lazy =
      start_supervised!(%{
        id: :lazy,
        start: {Agent, :start_link, [fn -> :lazy end, [name: name.("2")]]}
      })

    assert GenServer.whereis(own.("2")) == lazy
    assert {:error, _reason} = Agent.start(fn -> raise "no" end, name: name.("3"))
    {:via, LineName, mine} = name.("4")
    assert LineName.register_name(mine, self()) == :yes
    assert GenServer.whereis(name.("4")) == self()
    assert LineName.unregister_name(mine) == :ok
    assert GenServer.whereis(name.("4")) == nil
  end

  test "a line doesn't go up for a key of its own, nor while it doesn't know its keys" do
    id = "#{__MODULE__} #{System.unique_integer()}"
    name = &Plugin.name(LineName.thread(id, &1), :key)

    main =
      start_supervised!(%{
        id: :main,
        start: {Agent, :start_link, [fn -> :main end, [name: name.("main")]]}
      })

    # No process of the line.
    assert GenServer.whereis(name.("1")) == nil
    # One that hasn't started all processes yet.
    manages(id, "1", nil)
    assert GenServer.whereis(name.("1")) == nil
    # One that has had a process under the key.
    manages(id, "2", MapSet.new([:key]))
    assert GenServer.whereis(name.("2")) == nil
    # Nor does a line below it get past that one.
    manages(id, "2/3", MapSet.new())
    assert GenServer.whereis(name.("2/3")) == nil
    manages(id, "4", MapSet.new([:other]))
    assert GenServer.whereis(name.("4")) == main
  end
end
