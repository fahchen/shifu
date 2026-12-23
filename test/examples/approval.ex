defmodule Shifu.Examples.Approval do
  @moduledoc """
  Lets nothing be deployed that wasn't linted and approved.

  It doesn't know the plugin that lints, only `assigns.lint`. The application
  sees in the status of the Session what waits, and appends `"approved"` or
  `"denied"` with the source and the arguments of the call. Other arguments need
  another approval.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init_session(session, _opts), do: put_private(session, :decisions, %{})

  # Only the application may decide. Who wrote an entry is filled in by the
  # kernel, so no plugin can pretend to be the application.
  @impl Shifu.Plugin
  def apply_entry(session, %{type: :custom, data: %{by: :app, name: name, data: decision}})
      when name in ["approved", "denied"] do
    decisions = Map.put(session.private.decisions, decision.source, {name, decision.args})
    put_private(session, :decisions, decisions)
  end

  def apply_entry(session, _entry), do: session

  @impl Shifu.Plugin
  def before_append(session, %{type: :call_requested, data: %{executor: "deploy"} = data} = entry) do
    case {decision(session, data), session.assigns[:lint]} do
      {:denied, _lint} -> {:deny, "denied by the user"}
      {_decision, :failed} -> {:deny, "the lint found problems"}
      {_decision, :stale} -> {:hold, :waiting_for_lint}
      {:approved, _lint} -> {:ok, entry}
      {:none, _lint} -> {:hold, :needs_approval}
    end
  end

  # Nothing changes while it is being deployed.
  def before_append(session, %{type: :call_requested, data: %{executor: "edit_file"}} = entry),
    do: if(running?(session, "deploy"), do: {:hold, :deploying}, else: {:ok, entry})

  def before_append(_session, entry), do: {:ok, entry}

  defp decision(session, data) do
    case session.private.decisions[data.source] do
      {"denied", _args} -> :denied
      {"approved", args} when args == data.args -> :approved
      _none_or_for_something_else -> :none
    end
  end
end
