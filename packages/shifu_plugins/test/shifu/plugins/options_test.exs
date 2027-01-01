defmodule Shifu.Plugins.OptionsTest do
  use ExUnit.Case, async: true

  alias Shifu.Plugins.Options

  @allowed [:root, max: 1]

  test "options that are right come back with the defaults" do
    assert Enum.sort(Options.validate!([root: "a"], @allowed)) == [max: 1, root: "a"]
    assert Options.fetch!([root: "a"], :root) == "a"
  end

  test "options that are wrong are named, and no value is shown" do
    for {opts, said} <- [
          {[rot: "whisper", root: "whisper"], "unknown or repeated options [:rot]"},
          {[root: "whisper", root: "whisper"], "unknown or repeated options [:root]"},
          {["whisper"], "options have to be a keyword list"},
          {%{root: "whisper"}, "options have to be a keyword list"}
        ],
        do: assert_raise(ArgumentError, said, fn -> Options.validate!(opts, @allowed) end)

    assert_raise ArgumentError, "the option :root is missing", fn ->
      Options.fetch!([rot: "whisper"], :root)
    end
  end
end
