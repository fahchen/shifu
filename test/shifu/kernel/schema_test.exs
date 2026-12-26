defmodule Shifu.Kernel.SchemaTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Schema

  setup do
    {:ok, schema} =
      Schema.build(%{type: "object", required: ["path"], properties: %{path: %{type: "string"}}})

    %{schema: schema}
  end

  test "an empty schema allows anything" do
    assert {:ok, any} = Schema.build(%{})
    assert Schema.check_input(any, {:path, self()}) == :ok
    assert Schema.check_output(any, {:path, self()}) == :ok
  end

  test "a schema has to be one, and JSON" do
    assert Schema.build(nil) == {:error, :not_a_map}
    assert {:error, _reason} = Schema.build(%{type: "objekt"})
    assert {:error, _reason} = Schema.build(%{type: {:a, 1}})
  end

  test "input has strings as keys, the way it comes from a model", %{schema: schema} do
    assert Schema.check_input(schema, %{"path" => "a"}) == :ok
    assert {:error, [message]} = Schema.check_input(schema, %{"path" => 1})
    assert message == "#/path: value is not of type string"
    assert {:error, [message]} = Schema.check_input(schema, %{path: "a"})
    assert message == "it is not JSON"
  end

  test "a schema rejects values JSON cannot represent" do
    {:ok, loose} = Schema.build(%{type: "object"})

    for args <- [
          ~D[2026-12-26],
          %{"nested" => ~D[2026-12-26]},
          %{"nested" => [~D[2026-12-26]]},
          %{:value => 1, "value" => 2},
          %{"value" => [1 | %{}]},
          %{"value" => self()},
          %{"value" => <<255>>},
          %{<<255>> => "value"}
        ] do
      assert Schema.check_input(loose, args) == {:error, ["it is not JSON"]}
    end

    assert Schema.check_input(loose, %{"value" => [nil, true, false, 1, 1.5, "ok"]}) == :ok
  end

  test "keys of the input can be atoms, all the way down", %{schema: schema} do
    given = %{:path => "a", :at => [%{line: 1}, :end], "to" => %{nil => %{b: :c}}}

    assert Schema.string_keys(schema, given) ==
             %{"path" => "a", "at" => [%{"line" => 1}, :end], "to" => %{"nil" => %{"b" => :c}}}

    # What isn't JSON is left alone, and what allows anything too.
    same = [%{:a => 1, "a" => 2}, %{1 => :a}, ~D[2026-12-26], [1 | %{2 => 3}], {:path, %{a: 1}}]
    for args <- same, do: assert(Schema.string_keys(schema, args) == args)
    assert Schema.string_keys(:any, given) == given

    assert Schema.string_keys(schema, %{:valid => %{path: "a"}, "bad" => ~D[2026-12-26]}) ==
             %{"valid" => %{"path" => "a"}, "bad" => ~D[2026-12-26]}
  end

  test "output counts in the form it has as JSON", %{schema: schema} do
    assert Schema.check_output(schema, %{path: :a}) == :ok
    assert Schema.check_output(schema, %{"path" => "a", size: 1}) == :ok
    assert {:error, [message]} = Schema.check_output(schema, %{size: 1})
    assert message =~ "'path'"
    assert Schema.check_output(schema, %{path: {:a, 1}}) == {:error, ["it is not JSON"]}
  end
end
