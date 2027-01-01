defmodule Shifu.Session.Call do
  @moduledoc """
  A call as the Session knows it.

    * `tool`, `args`, `source` - from its `:call_requested` entry
    * `mode` - `:foreground` calls belong to the Run, `:background` calls to
      the Session
    * `fork` - `true` if it opens a fork, `:continue` if it gives one more to do, and
      `:close` if it closes one
    * `meta` - from the request, merged with the one from moving it to the
      background. The kernel doesn't interpret it.
    * `stopping` - a stop covers this call, whether it was meant for the call
      alone or for the Run, or the call that has asked for it from inside is over
    * `outcome` - `nil` until the call is finished
    * `interrupted` - how often it was cut off by a crash
    * `lost_at` - the position of the entry that it ended with if that isn't its
      `:call_finished`, see `Shifu.Plugin.lost_calls/2`
  """

  use TypedStructor

  alias Shifu.Entry

  typed_structor do
    field :tool, String.t(), enforce: true
    field :args, term()
    field :source, term()
    field :outcome, Entry.outcome()
    field :mode, :foreground | :background, default: :foreground
    field :fork, boolean() | :continue | :close, default: false
    field :meta, map(), default: %{}
    field :stopping, boolean(), default: false
    field :interrupted, non_neg_integer(), default: 0
    field :lost_at, Entry.position()
  end
end
