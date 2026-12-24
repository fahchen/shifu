defmodule Shifu.Examples.BackgroundTests do
  @moduledoc """
  Runs `"run_tests"` in the background after files were changed, and brings that
  tool. The option `:test` is a function that runs them.

  The model doesn't wait for them. If something changes while they run, they are
  stopped and started again. Tests the model asked for are left alone.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_agent, opts) do
    test = Keyword.get(opts, :test, fn -> {:ok, :passed} end)
    note = %{note: "the tests run in the background"}

    tests = %Shifu.Tool{
      name: "run_tests",
      schema: %{type: "object"},
      run: fn _args, context -> Shifu.background(context, note, test) end
    }

    %{tools: [tests], private: %{needed: false, id: nil}}
  end

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_requested, data: %{source: __MODULE__}} = entry),
    do: session |> put_private(:id, entry.position) |> put_private(:needed, false)

  def apply_entry(session, %{type: :call_finished, data: %{call_id: id}}) do
    call = session.calls[id]
    mine? = id == session.private.id

    cond do
      # The Run was stopped before they were in the background. The next one runs
      # them.
      mine? and call.mode == :foreground and stopping?(session) ->
        session |> put_private(:id, nil) |> put_private(:needed, true)

      mine? ->
        put_private(session, :id, nil)

      call.tool == "edit_file" and call.outcome != :denied ->
        put_private(session, :needed, true)

      true ->
        session
    end
  end

  def apply_entry(session, _entry), do: session

  @impl Shifu.Plugin
  def propose(%{run: nil}), do: :pass

  def propose(session) do
    id = session.private.id
    tests = session.calls[id]

    cond do
      not session.private.needed or running?(session, "edit_file") ->
        :pass

      tests == nil ->
        {:ok, [call("run_tests")]}

      tests.stopping ->
        :pass

      true ->
        {:ok, [stop_call(id)]}
    end
  end
end
