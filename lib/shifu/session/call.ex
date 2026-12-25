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

  alias Shifu.Entry

  @enforce_keys [:tool]
  defstruct [
    :tool,
    :args,
    :source,
    :outcome,
    mode: :foreground,
    meta: %{},
    stopping: false
  ]

  @type t :: %__MODULE__{
          tool: String.t(),
          args: term(),
          source: term(),
          mode: :foreground | :background,
          meta: map(),
          stopping: boolean(),
          outcome: Entry.outcome() | nil
        }
end
