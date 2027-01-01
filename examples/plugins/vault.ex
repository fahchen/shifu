defmodule Shifu.Examples.Vault do
  @moduledoc """
  A source for `Shifu.Plugins.Secrets` that reads from a vault, such as HashiCorp Vault,
  through a cache.

  The application starts the cache, and names the secrets by their paths:

      {Vault.Cache, name: MyVault, read: {MyVaultClient, :read, [client]}}

      {Shifu.Plugins.Secrets, secrets: %{"github" => {Vault, {MyVault, "kv/agents/github"}}}}

  Shifu asks the source each time a value is used. How long one is good for, and when
  to get a new one, is up to the source, which is here `Shifu.Examples.Vault.Cache`.
  """

  @behaviour Shifu.Plugins.Secrets.Source

  alias Shifu.Examples.Vault.Cache

  @impl Shifu.Plugins.Secrets.Source
  def fetch({cache, path}), do: Cache.fetch(cache, path)
end
