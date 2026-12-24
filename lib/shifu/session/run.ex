defmodule Shifu.Session.Run do
  @moduledoc """
  The open Run of a Session, as two places on the Tape.

    * `started_at` - the input or call that opened it. Once it is being stopped,
      the first input after the stop.
    * `stopped_at` - the last stop of the Run, `nil` if there is none. The Run
      stays open until its foreground calls are finished.

  Which of them comes later tells how it goes on. An input after the stop is a
  new start: the next Run opens there as soon as this one is finished. Another
  stop comes after that input, and so covers it too.
  """

  @enforce_keys [:started_at]
  defstruct [:started_at, :stopped_at]

  @type t :: %__MODULE__{
          started_at: Shifu.Entry.position(),
          stopped_at: Shifu.Entry.position() | nil
        }
end
