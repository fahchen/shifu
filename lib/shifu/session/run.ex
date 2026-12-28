defmodule Shifu.Session.Run do
  @moduledoc """
  The open Run of a Session, as two places in its line, numbers of entries.

    * `started_at` - the input or call that opened it. Once it is being stopped,
      the first input after the stop.
    * `stopped_at` - the last stop of the Run, `nil` if there is none. The Run
      stays open until its foreground calls are finished.
    * `failed` - the plugin that broke with every try, if that is why the Run is
      being stopped, see `:on_crash` in `Shifu.Plugin`

  Which of them comes later tells how it goes on. An input after the stop is a
  new start: the next Run opens there as soon as this one is finished. Another
  stop comes after that input, and so covers it too.
  """

  use TypedStructor

  typed_structor do
    field :started_at, Shifu.Entry.line_number(), enforce: true
    field :stopped_at, Shifu.Entry.line_number()
    field :failed, Shifu.Plugin.id()
  end
end
