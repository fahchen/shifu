defmodule Shifu.PluginsTest do
  use ExUnit.Case, async: true

  alias Shifu.Plugins

  test "default/1 puts the plugins of the application first, and the loop last" do
    provider = {Plugins.Model.OpenAI, base_url: "http://localhost:11434/v1"}
    opts = [model_params: %{model: "m"}, system: "Be brief.", provider: provider, max_repeats: 2]

    assert Plugins.default([plugins: [MyApp.Dice, {MyApp.Notes, dir: "n"}]] ++ opts) == [
             MyApp.Dice,
             {MyApp.Notes, dir: "n"},
             {Plugins.Model, system: "Be brief.", provider: provider},
             {Plugins.DefaultLoop, model_params: %{model: "m"}, max_repeats: 2}
           ]

    assert [{Plugins.Model, _model}, {Plugins.DefaultLoop, []}] =
             Plugins.default(provider: provider)
  end

  test "default/1 refuses :plugins that are no list" do
    assert_raise ArgumentError, ~r/:plugins option/, fn ->
      Plugins.default(plugins: MyApp.Dice)
    end
  end
end
