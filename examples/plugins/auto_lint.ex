defmodule Shifu.Examples.AutoLint do
  @moduledoc """
  Runs `"lint"` after files were changed with `"edit_file"`, and brings that tool.

  It goes before the loop, so the lint runs before the model is asked again.
  `assigns.lint` tells other plugins where things stand: nothing if no file was
  changed yet, `:stale` as long as there is a change that wasn't checked, then
  `:ok` or `:failed`. The option `:lint` is a named function that returns the problems it
  finds as a list.

  Files stay changed when a Session is rewound, so it looks at the whole Tape and
  remembers changes that the line has left.
  """

  use Shifu.Plugin, on_crash: :fail_run

  alias Shifu.Entry

  @schema NimbleOptions.new!(lint: [type: {:fun, 0}, redact: true])

  @impl Shifu.Plugin
  def init(_thread, opts) do
    find_problems = Keyword.get(NimbleOptions.validate!(opts, @schema), :lint, fn -> [] end)

    lint = %Shifu.Tool{
      name: "lint",
      description: "Looks for problems in the files.",
      input_schema: %{type: "object"},
      output_schema: %{type: "array", items: %{type: "string"}},
      run: fn _args, _context -> {:ok, find_problems.()} end
    }

    # `calls` has the tool of each of the two that has no outcome yet.
    private = %{dirty: false, latest: nil, before: nil, calls: %{}}
    %{tools: [lint], private: private, whole_tape: true}
  end

  # The last lint no longer counts once a change begins.
  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_requested, data: %{tool: "edit_file"}} = entry) do
    session
    |> note(entry, "edit_file")
    |> put_private(:before, session.assigns[:lint])
    |> assign(:lint, :stale)
  end

  def apply_entry(session, %{type: :call_requested, data: %{tool: "lint"}} = entry) do
    session
    |> note(entry, "lint")
    |> put_private(:dirty, false)
    |> put_private(:latest, Entry.position(entry))
  end

  # Those that were cut off with the Run have no entry of their own.
  def apply_entry(session, %{type: type} = entry) when type in [:run_restarted, :run_finished],
    do: entry |> lost_calls(session) |> Enum.reduce(session, &apply_entry(&2, &1))

  # The call was open where a line goes on from. If something becomes of
  # it, that is another entry.
  def apply_entry(session, %{type: :call_finished, data: %{outcome: :cancelled, value: left}})
      when left in [:forked, :rewound],
      do: session

  def apply_entry(session, %{type: :call_finished, data: %{call_id: call} = data}) do
    interrupted? = stopping?(session)
    {tool, calls} = Map.pop(session.private.calls, call)
    session = put_private(session, :calls, calls)

    case tool do
      # It never started, which is written together with the request.
      "edit_file" when data.outcome == :denied ->
        assign(session, :lint, session.private.before)

      # A change that failed or was cancelled may be half done.
      "edit_file" ->
        need_lint(session)

      # Interrupted by a stop, or its node went down. It only reads, so
      # another one does no harm.
      "lint" when interrupted? or data.outcome in [:cancelled, :unknown] ->
        need_lint(session)

      # An older lint may end later if it was moved to the background.
      "lint" when call == session.private.latest ->
        assign(session, :lint, result(session, data))

      _other ->
        session
    end
  end

  @impl Shifu.Plugin
  def propose(session) do
    if session.private.dirty and session.run != nil and not busy?(session),
      do: {:ok, [call("lint")]},
      else: :pass
  end

  defp note(session, entry, tool) do
    calls = Map.put(session.private.calls, Entry.position(entry), tool)
    put_private(session, :calls, calls)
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
