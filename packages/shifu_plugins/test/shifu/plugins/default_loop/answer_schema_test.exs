defmodule Shifu.Plugins.DefaultLoop.AnswerSchemaTest do
  use ExUnit.Case, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Kernel.Schema

  test "it takes what the loop can work with" do
    {:ok, schema} = Schema.build(DefaultLoop.answer_schema())
    tool = %{id: "t1", name: "read", args: %{"path" => "a"}}
    assert Schema.check_output(schema, %{text: nil, tools: [tool], usage: %{input: 3}}) == :ok

    for less <- [%{text: "hi"}, %{tools: [tool]}, %{}],
        do: assert(Schema.check_output(schema, less) == :ok)

    for wrong <- [%{text: 1}, %{tools: nil}, %{tools: [%{name: "read"}]}, "hi", []],
        do: assert({:error, [_error | _more]} = Schema.check_output(schema, wrong))
  end
end
