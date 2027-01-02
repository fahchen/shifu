defmodule Shifu.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/fahchen/shifu"

  def project do
    [
      app: :shifu,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      dialyzer: dialyzer(),
      test_coverage: [summary: [threshold: 100]],
      description:
        "Event-sourced agent runtime: every fact about a Session is an entry on a durable " <>
          "Tape, so an agent goes on after a crash.",
      package: package(),
      source_url: @source_url,
      docs: docs()
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {Shifu.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:jsv, "~> 0.29"},
      {:nimble_options, "~> 1.2"},
      # Only writes code: nothing of it is there at runtime.
      {:typed_structor, "~> 0.6.1", runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40.5", only: :dev, runtime: false}
    ]
  end

  defp aliases do
    [
      # Also in the tests: a callback with a wrong name is only a warning.
      test: "test --warnings-as-errors",
      precommit: [
        "compile --warnings-as-errors",
        "deps.unlock --unused",
        "format",
        "credo --strict",
        "dialyzer",
        "test --cover"
      ]
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/packages/shifu/CHANGELOG.md"
      },
      # Not the default: that has priv in it, where Dialyzer keeps its PLTs.
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md", "LICENSE"],
      # Nobody is to call the kernel.
      filter_modules: fn module, _metadata ->
        not String.starts_with?(inspect(module), "Shifu.Kernel.")
      end,
      # Named in the documentation, but not a part of the package.
      skip_code_autolink_to: &String.starts_with?(&1, ["Shifu.Plugins.", "Shifu.Examples."]),
      source_url_pattern: "#{@source_url}/blob/main/packages/shifu/%{path}#L%{line}",
      groups_for_modules: [
        Storage: ~r/^Shifu\.Tape/
      ]
    ]
  end

  defp dialyzer do
    [
      # What test/support uses.
      plt_add_apps: [:ex_unit],
      plt_local_path: "priv/plts/shifu.plt",
      plt_core_path: "priv/plts/core.plt"
    ]
  end
end
