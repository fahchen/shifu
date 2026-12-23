defmodule Shifu.Examples.Pause do
  @moduledoc """
  Lets the application pause and resume.

  Only new calls wait. One whose request is on the Tape already goes on. The
  application appends a custom entry called `"paused"` or `"resumed"`.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init_session(session, _opts), do: put_private(session, :paused, false)

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :custom, data: %{by: :app, name: "paused"}}),
    do: put_private(session, :paused, true)

  def apply_entry(session, %{type: :custom, data: %{by: :app, name: "resumed"}}),
    do: put_private(session, :paused, false)

  def apply_entry(session, _entry), do: session

  @impl Shifu.Plugin
  def before_append(session, %{type: :call_requested} = entry),
    do: if(session.private.paused, do: {:hold, :paused}, else: {:ok, entry})

  def before_append(_session, entry), do: {:ok, entry}
end
