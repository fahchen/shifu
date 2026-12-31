defmodule Shifu.DefaultLoop.RenamedToolTest do
  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop

  # As the documentation of `prepare_entry/2` has it.
  defmodule Names do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def prepare_entry(_session, %{data: %{value: %{tools: [_first | _more]}}} = entry),
      do: update_in(entry.data.value.tools, fn tools -> Enum.map(tools, &rename/1) end)

    defp rename(%{name: "Edit"} = tool), do: %{tool | name: "edit_file"}
    defp rename(tool), do: tool
  end

  # Asks for a tool under a name of its own, until it has a result.
  defp answer(_args, %{session: %{assigns: %{messages: messages}}}) do
    if Enum.any?(messages, &(&1.role == :tool)),
      do: {:ok, %{text: "done", tools: []}},
      else: {:ok, %{text: nil, tools: [%{name: "Edit", args: %{"path" => "a"}}]}}
  end

  test "a plugin corrects the name of a tool in the answer of the model", context do
    edit = [input_schema: %{type: "object"}, run: fn args, _context -> {:ok, args} end]
    toolbox = %{"model" => [run: &answer/2], "edit_file" => edit}
    session = start(context, plugins: [Names, DefaultLoop], toolbox: toolbox)
    :ok = send_and_wait(session, "m1", "go")
    await(fn -> List.last(types(context)) == :run_finished end)

    calls = for %{type: :call_requested, data: data} <- entries(context), do: data.tool
    assert calls == ["model", "edit_file", "model"]

    assert [
             %{role: :user},
             %{role: :assistant, content: %{tools: [%{name: "edit_file"}]}},
             %{role: :tool, name: "edit_file", content: {:ok, %{"path" => "a"}}},
             %{role: :assistant, content: %{text: "done"}}
           ] = Shifu.status(session).assigns.messages
  end
end
