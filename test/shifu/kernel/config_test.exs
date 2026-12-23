defmodule Shifu.Kernel.ConfigTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Config
  alias Shifu.Kernel.PluginConfig
  alias Shifu.PluginCrash

  defmodule Tool do
    @behaviour Shifu.Executor

    @impl Shifu.Executor
    def run(args, _context), do: {:ok, args}
  end

  defmodule Lint do
    use Shifu.Plugin

    def executors(opts), do: Keyword.get(opts, :executors, %{"lint" => Tool})
  end

  defmodule OtherLint do
    use Shifu.Plugin

    def executors(_opts), do: %{"lint" => {Tool, strict: true}}
  end

  defmodule Gate do
    use Shifu.Plugin

    def before_append(_session, entry), do: {:ok, entry}
  end

  defmodule Broken do
    use Shifu.Plugin

    def executors(_opts), do: raise("no executors today")
  end

  test "plugins keep their order, and on_crash is not passed on to them" do
    assert {:ok, %Config{} = config} = Config.new([{Lint, on_crash: :skip, level: 2}, Gate])

    assert config.plugins == [
             %PluginConfig{module: Lint, opts: [level: 2], on_crash: :skip},
             %PluginConfig{module: Gate, opts: [], on_crash: :stop}
           ]
  end

  test "a module can be configured once" do
    assert Config.new([Lint, Gate, {Lint, level: 2}]) == {:error, {:duplicate_plugin, Lint}}
  end

  test "only a plugin can be configured" do
    for wrong <- [Tool, Shifu.NoSuchPlugin, "Lint"] do
      assert Config.new([wrong]) == {:error, {:not_a_plugin, wrong}}
    end
  end

  test "a plugin that checks entries can't be skipped" do
    assert Config.new([{Gate, on_crash: :skip}]) == {:error, {:cannot_skip, Gate}}

    assert Config.new([{Gate, on_crash: :ignore}]) ==
             {:error, {:invalid_on_crash, Gate, :ignore}}
  end

  describe "executors" do
    test "come from the application and the plugins" do
      assert {:ok, config} = Config.new([Lint, Gate], %{"deploy" => {Tool, region: "tokyo"}})
      assert config.executors == %{"lint" => {Tool, []}, "deploy" => {Tool, region: "tokyo"}}
    end

    test "of the application win, also over two plugins with the same name" do
      assert {:ok, config} = Config.new([Lint, OtherLint], %{"lint" => {Tool, own: true}})
      assert config.executors == %{"lint" => {Tool, own: true}}
    end

    test "with the same name in two plugins are an error" do
      assert Config.new([Lint, OtherLint]) ==
               {:error, {:duplicate_executor, "lint", [Lint, OtherLint]}}
    end

    test "must implement run" do
      assert Config.new([], %{"lint" => Gate}) == {:error, {:not_an_executor, "lint", Gate}}
      assert Config.new([], %{"lint" => 1}) == {:error, {:not_an_executor, "lint", 1}}

      assert Config.new([{Lint, executors: %{"lint" => Gate}}]) ==
               {:error, {:not_an_executor, "lint", Gate}}

      assert Config.new([{Lint, executors: :none}]) ==
               {:error, {:not_an_executor, Lint, :none}}
    end

    test "that can't be read keep the Session from starting" do
      assert {:error, %PluginCrash{plugin: Broken, callback: :executors, reason: reason}} =
               Config.new([Broken])

      assert reason == %RuntimeError{message: "no executors today"}
    end
  end

  test "a throw and an exit count as a crash too" do
    for {kind, function} <- [throw: fn -> throw(:up) end, exit: fn -> exit(:up) end] do
      assert {:crash, %PluginCrash{reason: {^kind, :up}, stacktrace: [_call | _callers]}} =
               PluginConfig.call(%PluginConfig{module: Enum}, :map, [
                 [1],
                 fn _one -> function.() end
               ])
    end

    assert {:crash, %PluginCrash{reason: :bad, stacktrace: []}} =
             PluginConfig.wrong_answer(%PluginConfig{module: Gate}, :next_step, :bad)
  end
end
