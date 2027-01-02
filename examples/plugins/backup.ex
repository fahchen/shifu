defmodule Shifu.Examples.Backup do
  @moduledoc """
  Runs `"backup"` before the model gets to change files with `"edit_file"`, and
  brings that tool. The option `:save` is a named function, such as
  `&MyApp.save/0`, that makes one.

  A call that is held isn't on the Tape, so this learns from the answer of the
  model what it wants. An `"edit_file"` that another plugin proposes by itself
  would wait for ever.
  """

  use Shifu.Plugin, on_crash: :fail_run

  @schema NimbleOptions.new!(save: [type: {:fun, 0}, redact: true])

  @impl Shifu.Plugin
  def init(_thread, opts) do
    save = Keyword.get(NimbleOptions.validate!(opts, @schema), :save, fn -> {:ok, :saved} end)

    backup = %Shifu.Tool{
      name: "backup",
      input_schema: %{type: "object"},
      run: fn _args, _context -> save.() end,
      internal: true
    }

    %{tools: [backup], private: %{backup: :none}}
  end

  @impl Shifu.Plugin
  # Those that were cut off with the Run have no entry of their own.
  def apply_entry(session, %{type: type} = entry) when type in [:run_restarted, :run_finished],
    do: entry |> lost_calls(session) |> Enum.reduce(session, &apply_entry(&2, &1))

  def apply_entry(session, %{type: :call_finished, data: %{call_id: id} = data}) do
    call = session.calls[id]

    cond do
      # The model may still have answered before it was stopped.
      call.tool == "model" and data.outcome == :ok and not call.stopping and
          Enum.any?(data.value.tools, &(&1.name == "edit_file")) ->
        put_private(session, :backup, :needed)

      session.private.backup == {:running, id} ->
        put_private(session, :backup, if(saved?(data), do: :done, else: :failed))

      true ->
        session
    end
  end

  def apply_entry(%{plugin: me} = session, %{type: :call_requested, data: %{source: me}} = entry),
    do: put_private(session, :backup, {:running, Shifu.Entry.position(entry)})

  # One that hasn't started is not needed any more.
  def apply_entry(session, %{type: :stop_requested, data: %{target: :run}}) do
    if session.private.backup == :needed,
      do: put_private(session, :backup, :none),
      else: session
  end

  @impl Shifu.Plugin
  def propose(session) do
    if session.private.backup == :needed and session.run != nil,
      do: {:ok, [call("backup", %{}, wake: false)]},
      else: :pass
  end

  @impl Shifu.Plugin
  def check_entry(session, %{type: :call_requested, data: %{tool: "edit_file"}}) do
    case session.private.backup do
      :done -> :ok
      :failed -> {:deny, "the backup failed"}
      _not_yet -> {:hold, :needs_backup}
    end
  end

  # It is there, even if nobody may see what the tool returned.
  defp saved?(%{outcome: :ok}), do: true
  defp saved?(%{outcome: :result_denied, value: %{was: :ok}}), do: true
  defp saved?(_data), do: false
end
