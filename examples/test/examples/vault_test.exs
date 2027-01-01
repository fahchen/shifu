defmodule Shifu.Examples.VaultTest do
  use ExUnit.Case, async: true

  alias Shifu.Examples.Vault
  alias Shifu.Examples.Vault.Cache

  @path "kv/agents/github"

  # A vault that is made up: it says what the test puts there, and that it was asked.
  def read(vault, test, path) do
    send(test, {:asked, path})
    Agent.get(vault, & &1.answer)
  end

  def now(vault), do: Agent.get(vault, & &1.now)

  setup context do
    vault =
      start_supervised!({Agent, fn -> %{answer: {:ok, "made-up-1"}, now: 0} end}, id: make_ref())

    name = {:global, {__MODULE__, context.test}}

    opts = [
      name: name,
      read: {__MODULE__, :read, [vault, self()]},
      ttl: 100,
      clock: {__MODULE__, :now, [vault]}
    ]

    start_supervised!({Cache, opts})
    %{vault: vault, key: {name, @path}, name: name}
  end

  defp change(vault, field, value), do: Agent.update(vault, &Map.put(&1, field, value))

  test "asks the vault once while the value is good", context do
    assert Vault.fetch(context.key) == {:ok, "made-up-1"}
    change(context.vault, :answer, {:ok, "made-up-2"})
    change(context.vault, :now, 99)
    assert Vault.fetch(context.key) == {:ok, "made-up-1"}
    assert_received {:asked, @path}
    refute_received {:asked, _path}
  end

  test "asks again once it is too old", context do
    assert Vault.fetch(context.key) == {:ok, "made-up-1"}
    change(context.vault, :answer, {:ok, "made-up-2"})
    change(context.vault, :now, 100)
    assert Vault.fetch(context.key) == {:ok, "made-up-2"}
  end

  test "says that the vault can't be reached, also with an old value", context do
    assert Vault.fetch(context.key) == {:ok, "made-up-1"}
    change(context.vault, :answer, {:error, :unavailable})
    change(context.vault, :now, 100)
    assert Vault.fetch(context.key) == {:error, :unavailable}

    # Nothing was kept of that, nor of the old one.
    change(context.vault, :now, 0)
    change(context.vault, :answer, {:error, :not_found})
    assert Vault.fetch(context.key) == {:error, :not_found}
  end

  test "can't be reached without its cache" do
    assert Vault.fetch({__MODULE__.NoCache, @path}) == {:error, :unavailable}
  end

  test "shows no value in its status", context do
    assert Vault.fetch(context.key) == {:ok, "made-up-1"}
    refute inspect(:sys.get_status(context.name)) =~ "made-up-1"
  end

  test "is a source of Shifu.Plugins.Secrets", context do
    opts = %{"github" => {Vault, context.key}}

    assert %{tools: [_secret, _variable]} =
             Shifu.Plugins.Secrets.init(Shifu.thread("vault example"), secrets: opts)

    assert_received {:asked, @path}
  end
end
