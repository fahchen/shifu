defmodule Shifu.DefaultLoop.AnswerSchemaTest do
  use ExUnit.Case, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Kernel.Schema

  test "it takes what the loop can work with" do
    {:ok, schema} = Schema.build(DefaultLoop.answer_schema())
    tool = %{id: "t1", name: "read", args: %{"path" => "a"}}
    assert Schema.check_output(schema, %{text: nil, tools: [tool], usage: %{input: 3}}) == :ok

    for wrong <- [%{text: "hi"}, %{text: 1, tools: []}, %{text: nil, tools: [%{name: "read"}]}],
        do: assert({:error, [_error | _more]} = Schema.check_output(schema, wrong))
  end
end
