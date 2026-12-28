defmodule Shifu.Session.Call do
  @moduledoc """
  A call as the Session knows it.

    * `tool`, `args`, `source` - from its `:call_requested` entry
    * `mode` - `:foreground` calls belong to the Run, `:background` calls to
      the Session
    * `meta` - from the request, merged with the one from moving it to the
      background. The kernel doesn't interpret it.
    * `stopping` - a stop covers this call, whether it was meant for the call
      alone or for the Run
    * `outcome` - `nil` until the call is finished
  """

  use TypedStructor

  alias Shifu.Entry

  typed_structor do
    field :tool, String.t(), enforce: true
    field :args, term()
    field :source, term()
    field :outcome, Entry.outcome()
    field :mode, :foreground | :background, default: :foreground
    field :fork, boolean(), default: false
    field :meta, map(), default: %{}
    field :stopping, boolean(), default: false
  end
end
