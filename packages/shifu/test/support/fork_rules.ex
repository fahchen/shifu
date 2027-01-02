defmodule Shifu.ForkRules do
  @moduledoc "What has to hold for the forks on any Tape."

  alias Shifu.Entry
  alias Shifu.Kernel.Lines

  @doc """
  What has to hold for forks, on a Tape with any number of lines: a fork is closed at most once,
  nothing comes after that on its line, all below it are closed before it, and each report is
  for calls that no other one is for.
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
          {closed == [] and closed_above?(lines, line), "the fork #{line} is left open"}
        ]

        problems ++ for({true, problem} <- found, do: problem)
    end
  end

  # One that was never opened counts as closed, also if it begins later.
  defp closed_above?(lines, line) do
    {parent, _number} = opening = Lines.opening(line)

    cond do
      parent == "main" or never_opened?(lines[parent], opening) -> false
      Enum.any?(lines[parent], &(&1.type == :fork_closed)) -> true
      true -> closed_above?(lines, parent)
    end
  end

  defp never_opened?(entries, call) do
    Enum.any?(
      entries,
      &match?(%{type: :call_finished, data: %{call_id: ^call, meta: %{opened: false}}}, &1)
    )
  end

  defp closing?(type), do: type in [:fork_reported, :fork_closed]
end
