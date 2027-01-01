defmodule Shifu.Examples.ApprovalTest do
  use Shifu.ExampleCase, async: true

  alias Shifu.Examples.Approval
  alias Shifu.Examples.AutoLint
  alias Shifu.Plugins.DefaultLoop

  @plugins [Approval, AutoLint, DefaultLoop]

  @scenarios %{
    "an edit, then a deploy, with a lint that finds something" => [
      plan: [["edit_file"], ["deploy"]],
      findings: 1
    ],
    "an edit and two more inputs" => [plan: [["edit_file"]], inputs: 3],
    "an edit and a deploy at once, and a stop" => [plan: [["edit_file", "deploy"]], stops: 1],
    "an edit, then an edit and a deploy" => [
      plan: [["edit_file"], ["edit_file", "deploy"]],
      findings: 1
    ],
    "a deploy and an edit at once, and a stop" => [plan: [["deploy", "edit_file"]], stops: 1],
    "a tool, another input and a stop" => [plan: [["search"]], inputs: 2, stops: 1],
    "a deploy, another input and two stops" => [plan: [["deploy"]], inputs: 2, stops: 2],
    "a model that fails" => [plan: [["search"]], model_errors: 4],
    "a model that fails, another input and a stop" => [model_errors: 4, inputs: 2, stops: 1],
    "a tool in the background" => [plan: [["search"]], moves: 1],
    "a tool in the background and a stop" => [plan: [["search"]], moves: 1, stops: 1],
    "a tool in the background, another input and a stop" => [
      plan: [["search"]],
      moves: 1,
      inputs: 2,
      stops: 1
    ],
    "a lint in the background and a stop" => [
      plan: [["edit_file"], ["edit_file", "deploy"]],
      moves: 1,
      stops: 1
    ],
    "a tool in the background, a model that fails and a stop" => [
      plan: [["search"]],
      moves: 1,
      model_errors: 3,
      stops: 1
    ],
    "an edit in the background, then an edit and a deploy" => [
      plan: [["edit_file"], ["edit_file", "deploy"]],
      moves: 1
    ]
  }

  for {name, scenario} <- @scenarios do
    test name do
      assert break_everywhere(@plugins, unquote(Macro.escape(scenario))) == []
    end
  end
end
