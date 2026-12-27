defmodule Shifu.Secrets.Ref do
  @moduledoc """
  Stands for a secret or a variable by its name, see `Shifu.secret/1` and
  `Shifu.variable/1`.

  It holds no value, so it may be in the options of a plugin, in a log or on a
  Tape. `Shifu.Secrets.fetch/2` gets the value.
  """

  use TypedStructor

  typed_structor do
    field :kind, :secret | :variable, enforce: true
    field :name, String.t(), enforce: true
  end
end
