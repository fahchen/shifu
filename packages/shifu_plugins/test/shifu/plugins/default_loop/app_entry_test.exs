defmodule Shifu.Plugins.DefaultLoop.AppEntryTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.Plugins.DefaultLoop

  test "one that is wrong isn't written, and can be sent again with the same ID", context do
    model = [run: fn _args, _context -> {:ok, %{text: "hello"}} end]
    session = start(context, plugins: [DefaultLoop], toolbox: %{"model" => model})

    wrong = Entry.custom_recorded("compacted", %{summary: "They said hi."})
    assert Shifu.append(session, "c1", wrong) == {:rejected, {:invalid_data, "compacted"}}

    # There is nothing to sum up, but the form is right.
    right = DefaultLoop.compacted({"main", 1}, "They said hi.")
    assert Shifu.append(session, "c1", right) == :ok
    assert [%{data: %{data: %{upto: {"main", 1}}}}] = entries(context)
  end
end
