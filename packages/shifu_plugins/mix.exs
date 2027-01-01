defmodule Shifu.Plugins.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/fahchen/shifu"

  def project do
    [
      app: :shifu_plugins,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      dialyzer: dialyzer(),
      test_coverage: [
        summary: [threshold: 100],
        # The helpers of the tests, most of which are those of the kernel.
        ignore_modules: [~r/^Shifu\.(?!Plugins\b)/, ~r/^Inspect\./]
      ],
      description:
        "Plugins for Shifu, the event-sourced agent runtime: a loop that asks a model, models, " <>
          "files, commands, forks and secrets.",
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
      extra_applications: [:logger, :crypto]
    ]
  end

  # The helpers of the kernel can't be a package: that would depend on what it is to test.
  defp elixirc_paths(:test),
    do: ["lib", "test/support", Path.expand("../shifu/test/support", __DIR__)]

  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      shifu_dep(),
      {:req, "~> 0.7.5"},
      {:nimble_options, "~> 1.2.0"},
      # Only writes code: nothing of it is there at runtime.
      {:typed_structor, "~> 0.6.1", runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40.5", only: :dev, runtime: false}
    ]
  end

  # By default from Hex, as for everybody else. See CLAUDE.md.
  defp shifu_dep do
    if System.get_env("SHIFU_LOCAL") == "1",
      do: {:shifu, path: "../shifu"},
      else: {:shifu, "~> 0.1"}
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
        "Changelog" => "#{@source_url}/blob/main/packages/shifu_plugins/CHANGELOG.md"
      },
      # Not the default: that has priv in it, where Dialyzer keeps its PLTs.
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md", "LICENSE"],
      # Named in the documentation, but not a part of the package.
      skip_code_autolink_to: &String.starts_with?(&1, "Shifu.Examples."),
      source_url_pattern: "#{@source_url}/blob/main/packages/shifu_plugins/%{path}#L%{line}",
      groups_for_modules: [
        Models: ~r/^Shifu\.Plugins\.Model/,
        Secrets: ~r/^Shifu\.Plugins\.Secrets/
      ]
    ]
  end

  defp dialyzer do
    [
      # What test/support uses.
      plt_add_apps: [:ex_unit],
      plt_local_path: "priv/plts/shifu_plugins.plt",
      plt_core_path: "priv/plts/core.plt"
    ]
  end
end
