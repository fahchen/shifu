defmodule Shifu.OldTapeTest do
  @moduledoc """
  A JSONL Tape that the code of 1a8f641 wrote: it opens, goes on, and can be rewound and forked.
  It is from before lines, rewinds and the list of plugins on the Tape.

  What is on it, by position:

      1-9    an input, a model request that asks for `search`, the answer, the end of the Run
      10-11  `assign/3` and a custom entry of the application
      12-15  a call of the application in the background, which finishes
      16-22  an input whose tool `deploy` is stopped with the Run
      23-26  left open: `watch` in the background, a model request, and an input

  It also has snapshots of that time.
  """

  use ExUnit.Case, async: true

  import Shifu.SessionCase, only: [await: 1, send_and_wait: 3]

  alias Shifu.DefaultLoop
  alias Shifu.Tape
  alias Shifu.Toolbox

  @moduletag :tmp_dir
  @moduletag :capture_log

  # Its own, because `Shifu.PluginListTest` has a Session "old" at the same time.
  @id "old_1a8f641"

  setup context do
    File.cp!("test/fixtures/tape_1a8f641.jsonl", Path.join(context.tmp_dir, "#{@id}.jsonl"))
    storage = {Shifu.Tape.Jsonl, dir: context.tmp_dir}
    on_exit(fn -> Shifu.close_session(@id) end)
    %{storage: storage, tape: Tape.new(@id, storage)}
  end

  # The model says what it was told last. No other tool may run: what is open on the
  # Tape is lost, and a rewind runs nothing again.
  @spec answer(term(), Shifu.Tool.Context.t()) :: Shifu.Tool.result()
  def answer(_args, context) do
    said = context.session |> said() |> List.last()
    {:ok, %{text: "heard #{said}", tools: []}}
  end

  defp said(session),
    do: for(%{role: :user, content: content} <- session.assigns.messages, do: content)

  defp open(storage, opts) do
    {:ok, session} = Shifu.start_session([id: @id, tape: storage] ++ opts)
    session
  end

  @doc false
  @spec never(term(), Shifu.Tool.Context.t()) :: Shifu.Tool.result()
  def never(_args, _context), do: {:ok, "ran again"}

  # Named functions, so that the list can be stored.
  defp plugins do
    others =
      for name <- ["search", "lint", "deploy", "watch"],
          into: %{},
          do: {name, [run: &__MODULE__.never/2]}

    model = [run: &__MODULE__.answer/2, output_schema: DefaultLoop.answer_schema()]
    [{Toolbox, tools: Map.put(others, "model", model)}, DefaultLoop]
  end

  defp rest(session) do
    await(fn ->
      case Shifu.status(session) do
        %{state: :ready, behind: 0, run: nil, calls: calls} = status when map_size(calls) == 0 ->
          status

        _busy ->
          nil
      end
    end)
  end

  defp read(tape) do
    {:ok, entries} = Tape.read(tape)
    entries
  end

  # The model is asked once a fork has concluded, and a Session at rest may be right
  # before that. A rewind that is `:busy` writes nothing, so it can be sent again.
  defp take_over(session, id, position),
    do: await(fn -> Shifu.rewind(session, id, position) == :ok end)

  # The names of the forks, in the order they were opened.
  defp forks(entries),
    do: entries |> Enum.map(& &1.line) |> Enum.uniq() |> Enum.reject(&is_nil/1)

  defp concluded(entries) do
    for %{
          type: :call_finished,
          line: nil,
          data: %{outcome: :ok, value: "heard " <> _said = value}
        } <-
          entries,
        do: value
  end

  defp tip(entries, line),
    do: entries |> Enum.filter(&(&1.line == line)) |> List.last() |> Map.fetch!(:position)

  test "opens, goes on, and can be rewound and forked", %{storage: storage, tape: tape} do
    old = read(tape)
    assert length(old) == 26

    session = open(storage, plugins: plugins())
    status = rest(session)

    # What was open is lost, and the request is made again.
    entries = read(tape)
    assert Enum.take(entries, 26) == old

    lost =
      for %{type: :call_finished, data: %{outcome: :unknown} = data} <- entries,
          do: {data.call_id, data.value}

    assert Enum.sort(lost) == [{23, :lost}, {25, :lost}]
    assert status.position == length(entries)
    assert %{mode: :plan, found: "a"} = status.assigns
    assert said(status) == ["look for a", "deploy it", "and now?"]
    assert List.last(status.assigns.messages).content.text == "heard and now?"

    :ok = send_and_wait(session, "m4", "go on")
    status = rest(session)
    assert List.last(status.assigns.messages).content.text == "heard go on"

    # To the end of the first Run, before the application has set anything.
    :ok = Shifu.rewind(session, "r1", 9)
    status = rest(session)
    assert said(status) == ["look for a"]
    assert status.assigns.found == "a"
    refute Map.has_key?(status.assigns, :mode)

    :ok = send_and_wait(session, "m5", "another way")
    status = rest(session)
    assert said(status) == ["look for a", "another way"]
    assert List.last(status.assigns.messages).content.text == "heard another way"

    # To where `deploy` was asked for and not finished: it is laid down, not run.
    before = length(read(tape))
    :ok = Shifu.rewind(session, "r2", 19)
    status = rest(session)

    assert [
             %{type: :branched, data: %{from: 19}},
             %{type: :stop_requested},
             %{type: :call_finished, data: %{call_id: 19, outcome: :cancelled, value: :branched}},
             %{type: :run_finished}
           ] = tape |> read() |> Enum.drop(before) |> Enum.reject(&(&1.type == :configured))

    assert said(status) == ["look for a", "deploy it"]
    assert status.assigns.mode == :plan

    :ok = send_and_wait(session, "m6", "once more")
    rest(session)

    # A fork from the end, and one from the first Run, which the Tape has from before
    # there were lines. Each is told something, and concludes with its answer.
    :ok = Shifu.fork(session, "try b", id: "f1")
    rest(session)
    :ok = Shifu.fork(session, "try c", id: "f2", from: 9)
    status = rest(session)

    entries = read(tape)
    assert [first, second] = forks(entries)
    assert concluded(entries) == ["heard try b", "heard try c"]
    assert said(status) == ["look for a", "deploy it", "once more"]

    # What a fork has can be taken over.
    take_over(session, "r3", tip(entries, second))
    assert said(rest(session)) == ["look for a", "try c"]
    take_over(session, "r4", tip(entries, first))
    status = rest(session)
    assert said(status) == ["look for a", "deploy it", "once more", "try b"]

    # Opened again, without the plugins: they are on the Tape now.
    :ok = Shifu.close_session(@id)
    again = rest(open(storage, []))
    assert again.position == status.position
    assert again.assigns == status.assigns

    refute Enum.any?(read(tape), &(&1.data[:value] == "ran again"))
  end
end
