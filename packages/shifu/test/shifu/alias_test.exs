defmodule Shifu.AliasTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Tape

  # Notes every input, counts its own notes and calls, and finishes nothing.
  defmodule Notes do
    use Shifu.Plugin

    def init(_thread, opts), do: %{private: %{text: opts[:text], notes: 0, calls: 0}}

    def prepare_entry(session, %{type: :input_received} = entry),
      do: {entry, [custom("note", session.private.text)]}

    def propose(%{run: nil}), do: :pass

    def propose(%{private: private}) do
      if private.calls < private.notes,
        do: {:ok, [call("lint", %{for: private.text})]},
        else: :pass
    end

    def apply_entry(%{plugin: me} = session, %{type: :custom_recorded, data: %{by: me}}),
      do: put_private(session, :notes, session.private.notes + 1)

    def apply_entry(%{plugin: me} = session, %{type: :call_requested, data: %{source: me}}),
      do: put_private(session, :calls, session.private.calls + 1)
  end

  @toolbox %{"lint" => [run: &__MODULE__.lint/2]}

  def lint(_args, _context), do: {:ok, :fine}

  defp who(context) do
    for %{type: type, data: data} <- entries(context),
        type in [:custom_recorded, :call_requested] do
      case data do
        %{by: by, data: text} -> {:note, by, text}
        %{source: source, args: %{for: text}} -> {:call, source, text}
      end
    end
  end

  test "the Tape has the module and the alias of a plugin, and it knows its own entries",
       context do
    plugins = [{Notes, text: "code"}, {Notes, as: :docs, text: "docs"}]
    options = [plugins: plugins, toolbox: @toolbox, snapshot_every: 2]
    session = start(context, options)
    assert send_and_wait(session, "m1", "hi") == :ok

    # Each made one call for its one note. Otherwise there would be more, or none.
    expected = [
      {:note, Notes, "code"},
      {:note, {Notes, :docs}, "docs"},
      {:call, Notes, "code"},
      {:call, {Notes, :docs}, "docs"}
    ]

    await(fn -> length(entries(context)) == 9 and who(context) == expected end)

    # Also after everything was computed again.
    crash(context)
    assert send_and_wait(session, "m2", "hi") == :ok
    await(fn -> length(entries(context)) == 18 end)
    assert who(context) == expected ++ expected
  end

  test "what a plugin wrote without an alias isn't of one that has an alias", context do
    written = [
      Entry.run_started(:model, true),
      Entry.input_received("m1", "hi"),
      put_in(Entry.custom_recorded("note", "code").data.by, Notes),
      Entry.call_requested("lint", %{for: "code"}, source: Notes),
      Entry.call_finished({"main", 4}, :ok, :fine),
      Entry.run_finished({"main", 1}, :completed)
    ]

    at = ~U[2026-12-23 12:30:00Z]

    written =
      for {entry, number} <- Enum.with_index(written, 1),
          do: Entry.put_position(entry, {"main", number}, at)

    :ok = Tape.append(context.tape, "main", 0, written)

    # The one with an alias has written none of it, so it has nothing to do.
    session =
      start(context,
        plugins: [{Notes, as: :docs, text: "docs"}, {Notes, text: "code"}],
        toolbox: @toolbox
      )

    assert Shifu.assign(session, :mode, :plan) == :ok
    await(fn -> match?(%{behind: 0, position: {"main", 8}}, Shifu.status(session)) end)
    assert who(context) == [{:note, Notes, "code"}, {:call, Notes, "code"}]
    assert send_and_wait(session, "m2", "hi") == :ok
    await(fn -> length(entries(context)) == 16 end)

    assert Enum.drop(who(context), 2) == [
             {:note, {Notes, :docs}, "docs"},
             {:note, Notes, "code"},
             {:call, {Notes, :docs}, "docs"},
             {:call, Notes, "code"}
           ]
  end

  test "the default loop works with an alias", context do
    model = fn _args, _context -> {:ok, %{text: "hello", tools: []}} end

    session =
      start(context, plugins: [{DefaultLoop, as: :main}], toolbox: %{"model" => [run: model]})

    assert send_and_wait(session, "m1", "hi") == :ok
    await(fn -> List.last(types(context)) == :run_finished end)
    assert [_run, _input, %{data: %{source: {DefaultLoop, :main}}} | _rest] = entries(context)
    assert %{messages: [_question, %{content: %{text: "hello"}}]} = Shifu.status(session).assigns
  end
end
