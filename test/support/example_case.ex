defmodule Shifu.ExampleCase do
  @moduledoc """
  For tests that play a Session with `Shifu.World` and break it on the way.
  """

  use ExUnit.CaseTemplate

  alias Shifu.FaultyTape
  alias Shifu.Flaky
  alias Shifu.Invariants
  alias Shifu.SessionCase
  alias Shifu.Tape
  alias Shifu.World

  # A Session of a scenario has between 5 and 40 groups. What breaks later than
  # its last one breaks nothing.
  @appends 17

  # What else happens differs from seed to seed. One is enough: each group, each way to break
  # and each scenario has a seed of its own.
  @seeds 1

  using do
    quote do
      import Shifu.ExampleCase
      @moduletag :capture_log
    end
  end

  @doc """
  Plays a scenario over and over. Each time something else happens right after a
  group is written, before the thread gets to act on it: the thread breaks, or all
  processes of the Session do, or a stop arrives. That is tried with the first
  group, the second and so on. Returns what is wrong.

  Takes the options of `Shifu.World.play/2`. The Tapes are in memory, unless
  there is a `:tape`. With `:faults` there is also a `Shifu.Flaky` that breaks that
  many times.
  """
  @spec break_everywhere([module() | {module(), keyword()}], keyword()) :: [term()]
  def break_everywhere(plugins, scenario) do
    walks =
      for what <- [:kill_thread, :kill_session, :stop], group <- 1..@appends, do: {what, group}

    for(break <- [:nothing | walks], seed <- 1..@seeds, do: {break, seed})
    |> Enum.map(&prepare(plugins, scenario, &1))
    |> Task.async_stream(&problems/1, ordered: false, timeout: 60_000)
    |> Enum.flat_map(fn {:ok, problems} -> problems end)
  end

  defp prepare(plugins, scenario, {break, seed}) do
    id = "#{inspect(break)} #{System.unique_integer([:positive])}"
    server = start_supervised!(Tape.Memory, id: make_ref())
    faults = start_supervised!(FaultyTape, id: make_ref())
    runs = start_supervised!({Agent, fn -> %{} end}, id: make_ref())
    plan(faults, id, break)

    {count, scenario} = Keyword.pop(scenario, :faults, 0)
    plugins = Enum.concat(plugins, flaky(count))
    {{adapter, opts}, scenario} = Keyword.pop(scenario, :tape, {Tape.Memory, server: server})
    tape = {FaultyTape, [adapter: adapter, faults: faults] ++ opts}
    seed = :erlang.phash2({scenario, break, seed})
    opts = [id: id, plugins: plugins, tape: tape, seed: seed] ++ scenario
    {break, opts, runs}
  end

  defp problems({break, opts, runs}) do
    played = World.play(opts, runs)

    for problem <- Invariants.check(played, Enum.map(opts[:plugins], &name/1)),
        do: {break, problem, Enum.map_join(played.entries, "\n", &show/1)}
  end

  defp flaky(0), do: []

  defp flaky(count) do
    faults = start_supervised!(%{id: make_ref(), start: {Flaky, :start_link, [count]}})
    [{Flaky, faults: faults, timeout: 20}]
  end

  defp show(entry), do: "#{entry.number} #{entry.type} #{inspect(entry.data)}"

  defp name(spec), do: with({plugin, _opts} <- spec, do: plugin)

  defp plan(_faults, _id, :nothing), do: :ok

  defp plan(faults, id, {what, group}),
    do: FaultyTape.after_group(faults, group, fn -> strike(what, id) end)

  # Runs in the main line, as it writes.
  defp strike(:kill_thread, _id), do: SessionCase.die(:thread)
  defp strike(:kill_session, _id), do: SessionCase.die(:session)

  # The stop is there before anything comes of the group. It isn't answered before that.
  defp strike(:stop, id),
    do: SessionCase.meanwhile(fn -> Shifu.stop(Shifu.thread(id), "right now", :run) end)
end
