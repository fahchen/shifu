defmodule Shifu.Plugins.Secrets.Ref do
  @moduledoc """
  Stands for a secret or a variable by its name, see `Shifu.Plugins.Secrets.secret/1` and
  `Shifu.Plugins.Secrets.variable/1`.

  It holds no value, so it may be in the options of a plugin, in a log or on a
  Tape. `Shifu.Plugins.Secrets.fetch/2` gets the value.
  """

  use TypedStructor

  typed_structor do
    field :kind, :secret | :variable, enforce: true
    field :name, String.t(), enforce: true
  end
end
