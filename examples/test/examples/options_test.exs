defmodule Shifu.Examples.OptionsTest do
  use ExUnit.Case, async: true

  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.BackgroundTests
  alias Shifu.Examples.Backup
  alias Shifu.Examples.Budget
  alias Shifu.Examples.Builds
  alias Shifu.Examples.Compaction
  alias Shifu.Examples.Dungeon
  alias Shifu.Examples.KeepUnclear
  alias Shifu.Examples.Memory
  alias Shifu.Examples.Redactor
  alias Shifu.Examples.SlackBridge
  alias Shifu.Examples.Vault.Cache

  for {plugin, option} <- [
        {AutoLint, :lint},
        {BackgroundTests, :test},
        {Backup, :save},
        {Budget, :max},
        {Builds, :service},
        {Compaction, :summarize},
        {Dungeon, :language},
        {KeepUnclear, :tools},
        {Memory, :recall},
        {Redactor, :secrets},
        {SlackBridge, :slack}
      ] do
    test "#{inspect(plugin)} names an option that is wrong, and shows no value" do
      init = &unquote(plugin).init(Shifu.thread("options"), &1)
      assert refused(init, [{unquote(option), "whisper"}]) =~ ":#{unquote(option)} option"
      assert refused(init, made_up: "whisper") =~ "unknown options [:made_up]"
    end
  end

  test "the cache of a vault names an option that is wrong, and shows no value" do
    assert refused(&Cache.start_link/1, name: :cache, read: "whisper") =~ ":read option"
  end

  defp refused(start, opts) do
    error = assert_raise NimbleOptions.ValidationError, fn -> start.(opts) end
    refute inspect(error) =~ "whisper"
    Exception.message(error)
  end
end
