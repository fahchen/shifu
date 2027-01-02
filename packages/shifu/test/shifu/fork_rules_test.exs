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

  test "of forks below others" do
    at = &put_position(&1, &2, DateTime.utc_now())
    outer = at.(fork_closed(:closed), {"2", 3})
    inner = at.(fork_started({"2", 1}), {"2/1", 1})
    told = at.(input_received(:user, "a"), {"2/1", 2})

    assert ["the fork 2/1 is left open"] = ForkRules.problems([outer, inner, told])
    assert ForkRules.problems([outer, inner, told, at.(fork_closed(:closed), {"2/1", 3})]) == []
    never = at.(call_finished({"2", 1}, :cancelled, nil, %{opened: false}), {"2", 2})
    assert ForkRules.problems([never, outer, inner, told]) == []
    # That was on its way when those above were closed.
    assert ForkRules.problems([outer, inner]) == []
  end
end
