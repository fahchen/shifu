defmodule Shifu.SetupHelper do
  @moduledoc """
  What a Session would set up, for tests of the parts of the kernel that need it.

  The plugins are asked right here, not in tasks.
  """

  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Setup

  @doc "Asks the plugins what they bring, and puts that together."
  @spec new(keyword()) :: {:ok, Setup.t()} | {:error, term()}
  def new(opts) do
    id = Keyword.fetch!(opts, :id)

    with {:ok, config} <- Config.new(opts[:plugins]),
         {:ok, parts} <- parts(config.pipeline.init, []),
         do: Setup.finish(config, id, parts, opts[:tools])
  end

  defp parts([], parts), do: {:ok, Enum.reverse(parts)}

  defp parts([plugin | later], parts) do
    thread = Shifu.thread("setup")

    {:ok, part} =
      Setup.part(plugin, Callback.call(plugin, :init, [thread, plugin.opts], &Setup.check/1))

    parts(later, [part | parts])
  end
end
