defmodule Shifu.ForkRules do
  @moduledoc "What has to hold for the forks on any Tape."

  alias Shifu.Entry

  @doc """
  What has to hold for forks, on a Tape with any number of lines: a fork is closed at most once,
  nothing comes after that on its line, and each report is for calls that no other one is for.
  """
  @spec problems([Entry.t()]) :: [String.t()]
  def problems(entries) do
    for {line, own} <- Enum.group_by(entries, & &1.line), line != "main", reduce: [] do
      problems ->
        {_before, closed} = Enum.split_while(own, &(&1.type != :fork_closed))
        # A copy of what a fork below it has reported is for no call.
        calls = for %{type: type, data: %{calls: calls}} <- own, closing?(type), do: calls
        calls = Enum.concat(calls)

        found = [
          {length(closed) > 1, "something comes after the fork #{line} was closed"},
          {calls != Enum.uniq(calls), "the fork #{line} answers a call twice"}
        ]

        problems ++ for({true, problem} <- found, do: problem)
    end
  end

  defp closing?(type), do: type in [:fork_reported, :fork_closed]
end
