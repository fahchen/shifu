defmodule Shifu.Examples.OutcomesTest do
  use Shifu.ExampleCase, async: true

  alias Shifu.Entry
  alias Shifu.Examples.Approval
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.BackgroundTests
  alias Shifu.Examples.Backup
  alias Shifu.Examples.Guard
  alias Shifu.Examples.SlackBridge
  alias Shifu.Fold
  alias Shifu.Plugins.DefaultLoop

  defmodule Silent do
    @moduledoc false
    def listen(_channel), do: :ok
  end

  @slack {SlackBridge, channel: "#dev", slack: Silent}
  @edits [["edit_file"], ["edit_file", "deploy"]]

  @scenarios %{
    "posts that nobody may see" => {[Guard, @slack], [inputs: 2, secrets: 2, post_errors: 2]},
    "posts that can't tell" => {[@slack], [inputs: 2, unknowns: 2, stops: 1]},
    "posts that break" => {[@slack], [inputs: 2, crashes: 2, post_errors: 1, stops: 1]},
    "a backup that nobody may see or that can't tell" =>
      {[Guard, Backup], [plan: @edits, secrets: 1, unknowns: 1, stops: 1]},
    "an edit without a backup" =>
      {[Guard, Approval, Backup, AutoLint], [plan: @edits, unknowns: 2]},
    "tests" =>
      {[Guard, BackgroundTests], [plan: @edits, secrets: 1, unknowns: 1, crashes: 1, stops: 1]},
    "everything" =>
      {[Guard, Approval, Backup, AutoLint, BackgroundTests, @slack],
       [
         plan: @edits,
         inputs: 2,
         secrets: 2,
         unknowns: 1,
         crashes: 1,
         stops: 1,
         moves: 1,
         post_errors: 1
       ]}
  }

  for {name, {plugins, scenario}} <- @scenarios do
    test name do
      plugins = Enum.concat(unquote(Macro.escape(plugins)), [DefaultLoop])
      assert break_everywhere(plugins, unquote(Macro.escape(scenario))) == []
    end
  end

  test "an edit that never started changes nothing about the last lint" do
    plugins = [AutoLint]
    edit = Entry.call_requested("edit_file", %{})
    denied = fn number -> [edit, Entry.call_finished({"main", number}, :denied, :no)] end
    session = Fold.apply_entries(Fold.new(plugins), plugins, [Entry.input_received("m1", "go")])

    linted = [
      edit,
      Entry.call_finished({"main", 2}, :ok, 1),
      Entry.call_requested("lint", %{}),
      Entry.call_finished({"main", 4}, :ok, [])
    ]

    session = Fold.apply_entries(session, plugins, linted)
    assert Fold.apply_entries(session, plugins, denied.(6)).assigns.lint == :ok
    session = Fold.apply_entries(session, plugins, [edit | denied.(7)])
    assert session.assigns.lint == :stale
  end
end
