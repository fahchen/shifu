defmodule Shifu.Examples.AutoLint do
  @moduledoc """
  Runs `"lint"` after files were changed with `"edit_file"`, and brings that tool.

  It goes before the loop, so the lint runs before the model is asked again.
  `assigns.lint` tells other plugins where things stand: nothing if no file was
  changed yet, `:stale` as long as there is a change that wasn't checked, then
  `:ok` or `:failed`. The option `:lint` is a function that returns the problems it
  finds as a list.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_agent, opts) do
    find_problems = Keyword.get(opts, :lint, fn -> [] end)

    lint = %Shifu.Tool{
      name: "lint",
      description: "Looks for problems in the files.",
      input_schema: %{type: "object"},
      output_schema: %{type: "array", items: %{type: "string"}},
      run: fn _args, _context -> {:ok, find_problems.()} end
    }

    %{tools: [lint], private: %{dirty: false, latest: nil, before: nil}}
  end

  # The last lint no longer counts once a change begins.
  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_requested, data: %{tool: "edit_file"}}),
    do: session |> put_private(:before, session.assigns[:lint]) |> assign(:lint, :stale)

  def apply_entry(session, %{type: :call_requested, data: %{tool: "lint"}} = entry),
    do: session |> put_private(:dirty, false) |> put_private(:latest, entry.position)

  def apply_entry(session, %{type: :call_finished, data: data}) do
    interrupted? = stopping?(session)

    case session.calls[data.call_id].tool do
      # It never started, which is written together with the request.
      "edit_file" when data.outcome == :denied ->
        assign(session, :lint, session.private.before)

      # A change that failed or was cancelled may be half done.
      "edit_file" ->
        need_lint(session)

      # Interrupted by a stop, or its node went down. It only reads, so another one
      # does no harm.
      "lint" when interrupted? or data.outcome == :unknown ->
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
  def propose(session) do
    if session.private.dirty and session.run != nil and not busy?(session),
      do: {:ok, [call("lint")]},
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
