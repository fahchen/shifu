defmodule Shifu.Starting do
  @moduledoc """
  A plugin with processes that start as the test says.

  `:fun` is a function, or a list of them, one for each process. See `waits/1`.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_thread, opts) do
    funs = opts[:fun] |> List.wrap() |> Enum.with_index()
    %{children: for({fun, id} <- funs, do: %{id: id, start: {Kernel, :apply, [fun, []]}})}
  end

  @doc """
  Sends `{:starting, pid}` and waits to be told `:go_on` or `{:fail, reason}`.
  """
  @spec waits(pid()) :: (-> {:ok, pid()} | {:error, term()})
  def waits(test) do
    fn ->
      send(test, {:starting, self()})

      receive do
        :go_on -> Elixir.Agent.start_link(fn -> nil end)
        {:fail, reason} -> {:error, reason}
      end
    end
  end
end
