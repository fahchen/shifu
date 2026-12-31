defmodule Shifu.Flaky do
  @moduledoc """
  A plugin that breaks now and then, in every way a plugin can.

  Its option `:faults` is a process started with `start_link/1`, which says how
  often.
  """

  use Shifu.Plugin

  @ways [:raise, :throw, :exit, :kill, :hang, :wrong, :leave_behind]

  @doc "Allows for this many faults."
  @spec start_link(non_neg_integer()) :: Agent.on_start()
  def start_link(count), do: Agent.start_link(fn -> count end)

  @impl Shifu.Plugin
  def init(_thread, opts), do: %{private: %{faults: opts[:faults]}}

  @impl Shifu.Plugin
  def propose(session), do: maybe(session, :pass)

  @impl Shifu.Plugin
  def prepare_entry(session, entry), do: maybe(session, entry)

  @impl Shifu.Plugin
  def revise_entry(session, entry), do: maybe(session, entry)

  @impl Shifu.Plugin
  def check_entry(session, _entry), do: maybe(session, :ok)

  @impl Shifu.Plugin
  def apply_entry(session, _entry), do: maybe(session, session)

  # Not every time, or it would always be the first few callbacks that break.
  defp maybe(session, answer) do
    if :rand.uniform(6) == 1 and Agent.get_and_update(session.private.faults, &{&1 > 0, &1 - 1}),
      do: @ways |> Enum.random() |> break(),
      else: answer
  end

  defp break(:raise), do: raise("oops")
  defp break(:throw), do: throw(:oops)
  defp break(:exit), do: exit(:oops)
  defp break(:kill), do: Process.exit(self(), :kill)
  defp break(:hang), do: Process.sleep(:infinity)
  defp break(:wrong), do: :wrong
  defp break(:leave_behind), do: spawn_link(fn -> Process.sleep(:infinity) end)
end
