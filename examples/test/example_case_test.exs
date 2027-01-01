defmodule Shifu.ExampleCaseTest do
  use Shifu.ExampleCase, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Examples.Redactor

  def others, do: ["something else"]

  test "tells what is wrong, and when" do
    # The Redactor doesn't know the secret that the tools return.
    plugins = [{Redactor, secrets: {__MODULE__, :others, []}}, DefaultLoop]

    assert [{_break, "a secret is on the Tape (" <> at, tape} | _more] =
             break_everywhere(plugins, plan: [["search"]], secrets: 3)

    assert {number, ")"} = Integer.parse(at)
    assert tape =~ ~r/^#{number} call_finished .*secret/m
  end
end
