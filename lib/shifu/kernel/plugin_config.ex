defmodule Shifu.Kernel.PluginConfig do
  @moduledoc """
  A plugin as it is configured for one Session.
  """

  use TypedStructor

  alias Shifu.Plugin

  @typedoc "What happens once every try has failed, see `Shifu.Plugin`."
  @type mark :: :skip | :fail_run

  typed_structor do
    field :module, module(), enforce: true
    field :as, atom()
    field :opts, keyword(), default: []
    field :on_crash, mark(), default: :skip
    field :timeout, timeout(), default: 5_000
    field :init_timeout, timeout(), default: 30_000
  end

  @doc "What tells the plugin apart from the others, also on the Tape."
  @spec id(t()) :: Plugin.id()
  def id(%__MODULE__{module: module, as: nil}), do: module
  def id(%__MODULE__{module: module, as: as}), do: {module, as}
end
