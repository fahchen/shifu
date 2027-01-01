defmodule Shifu.Tape.Jsonl.KernelTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Storage
  alias Shifu.SetupHelper
  alias Shifu.Tape

  @moduletag :tmp_dir

  defmodule Inputs do
    @moduledoc "Has all inputs in the assigns, as a conversation would be."
    use Shifu.Plugin

    @impl Shifu.Plugin
    def apply_entry(session, entry) do
      inputs = Map.get(session.assigns, :inputs, [])
      %{session | assigns: Map.put(session.assigns, :inputs, [entry.data | inputs])}
    end
  end

  @at ~U[2026-12-23 12:30:00Z]

  setup %{tmp_dir: dir} do
    %{tape: Tape.new("s_1", {Shifu.Tape.Jsonl, dir: dir})}
  end

  # The Session as it is after a start, and how many entries were applied for that.
  defp start(tape, version) do
    {:ok, setup} = SetupHelper.new(id: "s_1", plugins: [{Inputs, version: version}], tools: %{})
    {:ok, state, entries, _last} = Storage.load(tape, setup.state)
    {:ok, draft} = state |> Draft.new(@at, &Callback.call/4) |> Draft.catch_up(entries)
    {draft.state, length(entries)}
  end

  defp write(tape, state) do
    input = Entry.input_received("m#{state.session.number}", Base.encode64(:rand.bytes(300)))
    {:ok, draft} = state |> Draft.new(@at, &Callback.call/4) |> Draft.put(input)
    :ok = Storage.append(tape, "main", state.session.number, Draft.entries(draft))
    :ok = Storage.save_snapshot(tape, draft.state)
    draft.state
  end

  defp write(tape, state, count),
    do: Enum.reduce(1..count, state, fn _nth, state -> write(tape, state) end)

  test "a Session is the same after every start, with few entries to apply", %{tape: tape} do
    {state, 0} = start(tape, 1)

    Enum.reduce(1..100, state, fn number, state ->
      state = write(tape, state)
      assert {^state, applied} = start(tape, 1)
      assert applied <= div(number, 2) + 1
      state
    end)
  end

  test "a changed plugin starts from the first entry until the next snapshot", %{tape: tape} do
    {state, 0} = start(tape, 1)
    state = write(tape, state, 40)

    {changed, 40} = start(tape, 2)
    assert changed.session == state.session

    # The old snapshot is kept for now, though nobody can use it.
    changed = write(tape, changed)
    assert {^changed, 41} = start(tape, 2)

    changed = write(tape, changed, 40)
    assert {^changed, applied} = start(tape, 2)
    assert applied < 41
  end
end
