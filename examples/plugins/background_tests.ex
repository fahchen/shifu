defmodule Shifu.Examples.BackgroundTests do
  @moduledoc """
  Runs `"run_tests"` in the background after files were changed, and brings that
  tool. The option `:test` is a named function, such as
  `&MyApp.test/0`, that runs them.

  The model doesn't wait for them. If something changes while they run, they are
  stopped and started again. Tests the model asked for are left alone.
  """

  use Shifu.Plugin

  @schema NimbleOptions.new!(test: [type: {:fun, 0}, redact: true])

  @impl Shifu.Plugin
  def init(_thread, opts) do
    test = Keyword.get(NimbleOptions.validate!(opts, @schema), :test, fn -> {:ok, :passed} end)

    tests = %Shifu.Tool{
      name: "run_tests",
      description: "Runs the tests.",
      input_schema: %{type: "object"},
      output_schema: %{type: "string"},
      run: fn _args, _context -> test.() end,
      background: true
    }

    %{tools: [tests], private: %{needed: false, id: nil}}
  end

  @impl Shifu.Plugin
  def apply_entry(%{plugin: me} = session, %{type: :call_requested, data: %{source: me}} = entry),
    do: session |> put_private(:id, Shifu.Entry.position(entry)) |> put_private(:needed, false)

  # Those that were cut off with the Run have no entry of their own.
  def apply_entry(session, %{type: type} = entry) when type in [:run_restarted, :run_finished],
    do: entry |> lost_calls(session) |> Enum.reduce(session, &apply_entry(&2, &1))

  def apply_entry(session, %{type: :call_finished, data: %{call_id: id}}) do
    call = session.calls[id]
    mine? = id == session.private.id

    cond do
      # Their node went down. They do no harm, so they run again.
      mine? and call.outcome == :unknown ->
        session |> put_private(:id, nil) |> put_private(:needed, true)

      mine? ->
        put_private(session, :id, nil)

      call.tool == "edit_file" and call.outcome != :denied ->
        put_private(session, :needed, true)

      true ->
        session
    end
  end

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

      # Not for long. The Run stays open, so the next ones start in it.
      tests.stopping ->
        {:wait, :tests}

      true ->
        {:ok, [stop_call(id)]}
    end
  end
end
