defmodule Shifu.ForkRulesTest do
  use ExUnit.Case, async: true

  import Shifu.Entry

  alias Shifu.ForkRules

  test "of forks" do
    own = fn entries ->
      for {entry, number} <- Enum.with_index(entries, 1),
          do: put_position(entry, {"2", number}, DateTime.utc_now())
    end

    call = {"main", 2}
    reported = fork_reported("2", :ok, nil, calls: [call])
    closed = fork_closed(:closed)

    assert ForkRules.problems(own.([fork_started({"main", 1}), reported, closed])) == []

    assert ["the fork 2 answers a call twice"] =
             ForkRules.problems(own.([reported, reported]))

    assert ["something comes after the fork 2 was closed"] =
             ForkRules.problems(own.([closed, closed]))
  end
end
