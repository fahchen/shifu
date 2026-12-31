defmodule Shifu.DefaultLoop.AppEntryTest do
  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry

  defp session(context) do
    model = [run: fn _args, _context -> {:ok, %{text: "hello"}} end]
    start(context, plugins: [DefaultLoop], toolbox: %{"model" => model})
  end

  test "one that is wrong isn't written, and can be sent again with the same ID", context do
    session = session(context)

    for {name, wrong, right} <- [
          {"retract_input", %{id: "m1"}, DefaultLoop.retract_input("m1")},
          {"compacted", %{summary: "They said hi."},
           DefaultLoop.compacted({"main", 1}, "They said hi.")}
        ] do
      assert Shifu.append(session, name, Entry.custom_recorded(name, wrong)) ==
               {:rejected, {:invalid_data, name}}

      # There is no such input and nothing to sum up, but the form is right.
      assert Shifu.append(session, name, right) == :ok
    end

    assert [%{data: retracted}, %{data: compacted}] = entries(context)
    assert %{input_id: "m1"} = retracted.data
    assert %{upto: {"main", 1}} = compacted.data
  end
end
