defmodule Shifu.Examples.Pause do
  @moduledoc """
  Lets the application pause and resume.

  Only new calls wait. One whose request is on the Tape already goes on. The
  application appends a custom entry called `"paused"` or `"resumed"`.
  """

  use Shifu.Plugin, on_crash: :fail_run

  @impl Shifu.Plugin
  def init(_thread, _opts), do: %{private: %{paused: false}}

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :custom_recorded, data: %{by: :app, name: "paused"}}),
    do: put_private(session, :paused, true)

  def apply_entry(session, %{type: :custom_recorded, data: %{by: :app, name: "resumed"}}),
    do: put_private(session, :paused, false)

  @impl Shifu.Plugin
  def check_entry(session, %{type: :call_requested}),
    do: if(session.private.paused, do: {:hold, :paused}, else: :ok)
end
