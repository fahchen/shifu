defmodule Shifu.Examples.BackgroundTests do
  @moduledoc """
  Runs `"run_tests"` in the background after files were changed.

  The model doesn't wait for them. If something changes while they run, they are
  stopped and started again. Tests the model asked for are left alone.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init_session(session, _opts),
    do: session |> put_private(:needed, false) |> put_private(:id, nil)

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_requested, data: %{source: __MODULE__}} = entry),
    do: session |> put_private(:id, entry.position) |> put_private(:needed, false)

  def apply_entry(session, %{type: :call_finished, data: %{call_id: id}}) do
    call = session.calls[id]
    mine? = id == session.private.id

    cond do
      # The Run was stopped before they were in the background. The next one runs
      # them.
      mine? and call.mode == :foreground and session.run.stopping ->
        session |> put_private(:id, nil) |> put_private(:needed, true)

      mine? ->
        put_private(session, :id, nil)

      call.executor == "edit_file" ->
        put_private(session, :needed, true)

      true ->
        session
    end
  end

  def apply_entry(session, _entry), do: session

  @impl Shifu.Plugin
  def next_step(%{run: nil}), do: :pass

  def next_step(session) do
    id = session.private.id
    tests = session.calls[id]

    cond do
      # Just started. Nobody should wait for them.
      tests != nil and tests.mode == :foreground and not tests.stopping ->
        {:propose, [defer(id, %{note: "the tests run in the background"})]}

      not session.private.needed or running?(session, "edit_file") ->
        :pass

      tests == nil ->
        {:propose, [call("run_tests")]}

      tests.stopping ->
        :pass

      true ->
        {:propose, [stop_call(id)]}
    end
  end
end
