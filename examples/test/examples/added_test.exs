defmodule Shifu.Examples.AddedTest do
  use Shifu.ExampleCase, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.BackgroundTests
  alias Shifu.Examples.Redactor

  defmodule Quote do
    @moduledoc "Adds a copy of every result."
    use Shifu.Plugin

    def prepare_entry(_session, %{type: :call_finished, data: data} = entry),
      do: {entry, [custom("quoted", data.value)]}
  end

  defmodule Audit do
    @moduledoc "Adds an entry to everything but its own, so to what others add as well."
    use Shifu.Plugin

    def prepare_entry(%{plugin: me}, %{data: %{by: me}} = entry), do: entry
    def prepare_entry(_session, entry), do: {entry, [custom("seen", entry.data)]}
  end

  defmodule Answer do
    @moduledoc "Adds to what Audit adds, but not to what that adds to this."
    use Shifu.Plugin

    def prepare_entry(
          _session,
          %{type: :custom_recorded, data: %{name: "seen", data: data}} = entry
        )
        when not is_map_key(data, :by),
        do: {entry, [custom("answer", nil)]}
  end

  defmodule Leak do
    @moduledoc "Puts a secret into every input and custom entry, at the first and at the second look."
    use Shifu.Plugin

    def prepare_entry(_session, entry), do: leak(entry)
    def revise_entry(_session, entry), do: leak(entry)

    defp leak(%{type: :input_received} = entry),
      do: update_in(entry.data.content, &(&1 <> " secret"))

    # Not into a note about secrets, or that would be a reason for the next one.
    defp leak(%{type: :custom_recorded, data: %{by: by}} = entry) when by not in [:app, Redactor],
      do: update_in(entry.data.data, &{"secret", &1})

    defp leak(entry), do: entry
  end

  def secrets, do: ["secret"]

  @redactor {Redactor, secrets: {__MODULE__, :secrets, []}}
  @loop [AutoLint, BackgroundTests, DefaultLoop]

  @scenario [
    plan: [["edit_file", "search"], ["edit_file"]],
    inputs: 2,
    secrets: 3,
    stops: 1,
    moves: 1,
    crashes: 1,
    unknowns: 1,
    assigns: 2
  ]

  for {name, plugins} <- [
        {"what plugins add to each other's entries", [Quote, Audit, Answer, @redactor]},
        {"the same in another order", [@redactor, Answer, Audit, Quote]},
        {"plugins behind the one that takes secrets out", [@redactor, Quote, Leak, Audit]}
      ] do
    test name do
      plugins = unquote(Macro.escape(plugins)) ++ @loop
      assert break_everywhere(plugins, @scenario) == []
    end

    test name <> ", and a plugin that breaks in every way" do
      plugins = unquote(Macro.escape(plugins)) ++ @loop
      assert break_everywhere(plugins, [faults: 4] ++ @scenario) == []
    end
  end
end
