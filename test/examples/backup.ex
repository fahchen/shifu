defmodule Shifu.Examples.Backup do
  @moduledoc """
  Runs `"backup"` before the model gets to change files with `"edit_file"`.

  A call that is held isn't on the Tape, so this learns from the answer of the
  model what it wants. An `"edit_file"` that another plugin proposes by itself
  would wait for ever.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init_session(session, _opts), do: put_private(session, :backup, :none)

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_finished, data: %{call_id: id} = data}) do
    call = session.calls[id]

    cond do
      # A model that keeps its answers may still give one after a stop.
      call.executor == "model" and data.outcome == :ok and not call.stopping and
          Enum.any?(data.value.tools, &(&1.name == "edit_file")) ->
        put_private(session, :backup, :needed)

      session.private.backup == {:running, id} ->
        put_private(session, :backup, if(data.outcome == :ok, do: :done, else: :failed))

      true ->
        session
    end
  end

  def apply_entry(session, %{type: :call_requested, data: %{source: __MODULE__}} = entry),
    do: put_private(session, :backup, {:running, entry.position})

  # One that hasn't started is not needed any more.
  def apply_entry(session, %{type: :stop_requested, data: %{target: :run}}) do
    if session.private.backup == :needed,
      do: put_private(session, :backup, :none),
      else: session
  end

  def apply_entry(session, _entry), do: session

  @impl Shifu.Plugin
  def next_step(session) do
    if session.private.backup == :needed and session.run != nil,
      do: {:propose, [call("backup", %{}, wake: false)]},
      else: :pass
  end

  @impl Shifu.Plugin
  def before_append(session, %{type: :call_requested, data: %{executor: "edit_file"}} = entry) do
    case session.private.backup do
      :done -> {:ok, entry}
      :failed -> {:deny, "the backup failed"}
      _not_yet -> {:hold, :needs_backup}
    end
  end

  def before_append(_session, entry), do: {:ok, entry}
end
