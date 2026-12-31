defmodule Shifu.Session.Run do
  @moduledoc """
  The open Run of a line: one request to the model with the calls it asks for, or calls
  that the application or a plugin has started. A line has at most one.

    * `id` - the position of its `:run_started` entry
    * `kind` - `:model` if it is there to ask the model, `:call` if it only waits for calls
    * `stopping` - it is about to end, because it was stopped or fails. Nothing starts in
      it any more, and it ends once its foreground calls have.
  """

  use TypedStructor

  typed_structor do
    field :id, Shifu.Entry.position(), enforce: true
    field :kind, Shifu.Entry.kind(), enforce: true
    field :stopping, boolean(), default: false
  end
end
