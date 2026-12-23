defmodule Shifu.Session.Run do
  @moduledoc """
  The open Run of a Session.

    * `started_at` - position of the input or call that opened it
    * `stopping` - a stop was requested, and its foreground calls are not all
      finished yet
    * `next` - position of the first input that arrived while stopping. The
      next Run starts there as soon as this one is finished.
  """

  @enforce_keys [:started_at]
  defstruct [:started_at, :next, stopping: false]

  @type t :: %__MODULE__{
          started_at: Shifu.Entry.position(),
          stopping: boolean(),
          next: Shifu.Entry.position() | nil
        }
end
