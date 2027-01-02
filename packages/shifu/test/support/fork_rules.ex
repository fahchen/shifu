defmodule Shifu.ForkRules do
  @moduledoc "What has to hold for the forks on any Tape."

  alias Shifu.Entry
  alias Shifu.Kernel.Lines

  @doc """
  What has to hold for forks, on a Tape with any number of lines: a fork is closed at most once,
  nothing comes after that on its line, all below it that have begun are closed too, and each
  report is for calls that no other one is for.
  """
  @spec problems([Entry.t()]) :: [String.t()]
  def problems(entries) do
    lines = Enum.group_by(entries, & &1.line)

    for {line, own} <- lines, line != "main", reduce: [] do
      problems ->
        {_before, closed} = Enum.split_while(own, &(&1.type != :fork_closed))
        # A copy of what a fork below it has reported is for no call.
        calls = for %{type: type, data: %{calls: calls}} <- own, closing?(type), do: calls
        calls = Enum.concat(calls)

        found = [
          {length(closed) > 1, "something comes after the fork #{line} was closed"},
          {calls != Enum.uniq(calls), "the fork #{line} answers a call twice"},
          {closed == [] and told?(own) and closed_above?(lines, line),
           "the fork #{line} is left open"}
        ]

        problems ++ for({true, problem} <- found, do: problem)
    end
  end

  # Its first group may be written late, when those above are closed and nobody is left to close
  # it. What it is told comes after that, and then only from a process.
  defp told?(own), do: Enum.any?(own, &(&1.type == :input_received))

  # One that was never opened, as its call says, has no such entry, nor have those below it.
  defp closed_above?(lines, line) do
    {parent, _number} = opening = Lines.opening(line)
    above = Map.get(lines, parent, [])

    not Enum.any?(above, &never_opens?(&1, opening)) and parent != "main" and
      (Enum.any?(above, &(&1.type == :fork_closed)) or closed_above?(lines, parent))
  end

  defp never_opens?(%{type: :call_finished, data: %{call_id: call, meta: meta}}, call),
    do: meta[:opened] == false

  defp never_opens?(_entry, _call), do: false

  defp closing?(type), do: type in [:fork_reported, :fork_closed]
end
