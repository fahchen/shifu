defmodule Shifu.Plugins.OptionsTest do
  use ExUnit.Case, async: true

  alias Shifu.Plugins.Options

  @schema Options.schema!(
            root: [type: :string, required: true],
            max: [type: {:or, [:pos_integer, {:in, [:infinity]}]}, default: 1],
            names: [type: {:list, :atom}, default: []],
            meta: [type: {:custom, Options, :map, []}, default: %{}],
            name: [type: {:custom, Options, :text, []}, default: "b"]
          )

  test "options that are right come back with the defaults" do
    opts = Options.validate!([root: "a", max: :infinity, meta: %{"b" => 1}], @schema)
    assert opts[:root] == "a"
    assert opts[:max] == :infinity
    assert opts[:meta] == %{"b" => 1}
    assert opts[:names] == []
  end

  test "options that are wrong are named, and no value is shown" do
    for {opts, said} <- [
          {["whisper"], ~r/^options have to be a keyword list$/},
          {%{root: "whisper"}, ~r/^options have to be a keyword list$/},
          {[rot: "whisper", root: "whisper"], ~r/^unknown or repeated options \[:rot\]$/},
          {[root: "whisper", root: "whisper"], ~r/^unknown or repeated options \[:root\]$/},
          {[names: [:a]], ~r/^required :root option not found/},
          {[root: ~c"whisper"], ~r/^invalid value for :root option: expected string$/},
          {[root: "a", max: "whisper"], ~r/:max option/},
          {[root: "a", names: [:a, "whisper"]], ~r/:names option/},
          {[root: "a", meta: [a: "whisper"]], ~r/:meta option: expected a map$/},
          {[root: "a", name: ""], ~r/:name option: expected a string that isn't empty$/},
          {[root: "a", name: ~c"whisper"], ~r/:name option: expected a string that isn't empty$/}
        ] do
      error = assert_raise ArgumentError, said, fn -> Options.validate!(opts, @schema) end
      refute error.message =~ "whisper"
      refute error.message =~ inspect(~c"whisper")
    end
  end
end
