defmodule Shifu.Examples.MixProject do
  use Mix.Project

  def project do
    [
      app: :shifu_examples,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      aliases: aliases(),
      dialyzer: dialyzer()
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

  # The helpers of the packages can't be a package: that would depend on what it is to test.
  defp elixirc_paths(:test) do
    [
      "plugins",
      "test/support",
      Path.expand("../packages/shifu/test/support", __DIR__),
      Path.expand("../packages/shifu_plugins/test/support", __DIR__)
    ]
  end

  defp elixirc_paths(_env), do: ["plugins"]

  defp deps do
    [
      # Both from here, whatever `shifu_plugins` depends on.
      {:shifu, path: "../packages/shifu", override: true},
      {:shifu_plugins, path: "../packages/shifu_plugins"},
      {:nimble_options, "~> 1.2"},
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
        "test"
      ]
    ]
  end

  defp dialyzer do
    [
      # What test/support uses.
      plt_add_apps: [:ex_unit],
      plt_local_path: "priv/plts/examples.plt",
      plt_core_path: "priv/plts/core.plt"
    ]
  end
end
