defmodule Shifu.Examples.AutoLint do
  @moduledoc """
  Runs `"lint"` after files were changed with `"edit_file"`.

  It goes before the loop, so the lint runs before the model is asked again.
  `assigns.lint` tells other plugins where things stand: nothing if no file was
  changed yet, `:stale` as long as there is a change that wasn't checked, then
  `:ok` or `:failed`. The executor returns the problems it found as a list.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init_session(session, _opts),
    do: session |> put_private(:dirty, false) |> put_private(:latest, nil)

  # The last lint no longer counts once a change begins.
  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_requested, data: %{executor: "edit_file"}}),
    do: assign(session, :lint, :stale)

  def apply_entry(session, %{type: :call_requested, data: %{executor: "lint"}} = entry),
    do: session |> put_private(:dirty, false) |> put_private(:latest, entry.position)

  def apply_entry(session, %{type: :call_finished, data: data}) do
    stopping? = session.run != nil and session.run.stopping

    case session.calls[data.call_id].executor do
      # A change that failed or was cancelled may be half done.
      "edit_file" ->
        need_lint(session)

      # Interrupted by a stop. The next Run does it.
      "lint" when stopping? ->
        need_lint(session)

      # An older lint may end later if it was moved to the background.
      "lint" when data.call_id == session.private.latest ->
        assign(session, :lint, result(session, data))

      _other ->
        session
    end
  end

  def apply_entry(session, _entry), do: session

  @impl Shifu.Plugin
  def next_step(session) do
    if session.private.dirty and session.run != nil and not busy?(session),
      do: {:propose, [call("lint")]},
      else: :pass
  end

  defp need_lint(session), do: session |> assign(:lint, :stale) |> put_private(:dirty, true)

  defp result(session, data) do
    cond do
      data.outcome != :ok or data.value != [] -> :failed
      session.private.dirty or running?(session, "edit_file") -> :stale
      true -> :ok
    end
  end
end
