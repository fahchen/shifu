defmodule Shifu.MixProject do
  use Mix.Project

  def project do
    [
      app: :shifu,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      dialyzer: dialyzer(),
      test_coverage: [summary: [threshold: 100]]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Shifu.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "examples/plugins", "test/support"]
  defp elixirc_paths(:dev), do: ["lib", "examples/plugins"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:jsv, "~> 0.29"},
      {:req, "~> 0.7.5"},
      # Only writes code: nothing of it is there at runtime.
      {:typed_structor, "~> 0.6.1", runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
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

  defp dialyzer do
    [
      # What test/support uses.
      plt_add_apps: [:ex_unit],
      plt_local_path: "priv/plts/shifu.plt",
      plt_core_path: "priv/plts/core.plt"
    ]
  end
end
