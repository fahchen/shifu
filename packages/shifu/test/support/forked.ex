defmodule Shifu.Forked do
  @moduledoc """
  A model and what else is needed to test forks.

  The model answers by what it was told last. `"wait " <> name` reports to the test
  and waits until that says what to answer. `"run " <> tool` asks for that tool.
  Anything else is answered with `"done: "` and itself.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Lines
  alias Shifu.SmallLoop
  alias Shifu.Tape

  @doc "A `\"model\"` tool that reports to `test`."
  @spec model(pid()) :: keyword()
  def model(test) do
    run = fn _args, context -> answer(test, context, List.last(said(context))) end
    [run: run]
  end

  @doc "A tool that reports to `test` and waits until that says what it returns."
  @spec held(pid(), String.t()) :: keyword()
  def held(test, name) do
    run = fn _args, context -> wait(test, name, context) end
    [run: run]
  end

  @doc "The plugins of a Session with those tools and the model."
  @spec toolbox(pid(), map()) :: map()
  def toolbox(test, tools \\ %{}), do: Map.merge(%{"model" => model(test)}, tools)

  @doc "A small loop, which is all the plugins these tests need."
  @spec plugins() :: [Shifu.Plugin.spec()]
  def plugins, do: [SmallLoop]

  @doc "All of the Tape, in one order."
  @spec tape(map()) :: [Entry.t()]
  def tape(context) do
    {:ok, lines} = Tape.Memory.read(context.id, %{}, Shifu.SessionCase.memory_options(context))
    {:ok, entries} = Lines.merge(%Lines{}, lines)
    entries
  end

  @doc "The entries of one line, without what it has from others."
  @spec line(map(), Entry.line()) :: [Entry.t()]
  def line(context, line), do: Enum.filter(tape(context), &(&1.line == line))

  @doc "The name of the fork that the call with that ID opened, `nil` before."
  @spec name(map(), term()) :: String.t() | nil
  def name(context, id) do
    Enum.find_value(tape(context), fn
      %{type: :call_requested, data: %{source: {:app, ^id}}} = entry ->
        entry |> Entry.position() |> Lines.child()

      _other ->
        nil
    end)
  end

  @doc "How the call with that ID ended, `nil` if it hasn't."
  @spec outcome(map(), term()) :: {Entry.outcome(), term()} | nil
  def outcome(context, id) do
    entries = tape(context)

    with name when name != nil <- name(context, id) do
      Enum.find_value(entries, &ended(&1, name))
    end
  end

  # The fork itself cancels the call, too, if it goes on from where that is open.
  defp ended(%{type: :call_finished, line: line, data: %{call_id: {line, _number}} = data}, name) do
    if Lines.child(data.call_id) == name, do: {data.outcome, data.value}
  end

  defp ended(_other, _name), do: nil

  defp said(%{session: %{assigns: assigns}}), do: assigns.messages

  # The test decides what a request is answered with.
  defp answer(test, context, %{role: :user, content: "wait " <> name}),
    do: wait(test, name, context)

  defp answer(_test, _context, %{role: :user, content: "run " <> tool}),
    do: {:ok, %{text: nil, tools: [%{name: tool, args: %{}}]}}

  defp answer(_test, _context, %{content: content}),
    do: {:ok, %{text: "done: #{inspect(content)}", tools: []}}

  defp wait(test, name, context) do
    send(test, {:waiting, name, self(), context})

    receive do
      {:say, text} -> {:ok, %{text: text, tools: []}}
      {:return, result} -> result
    end
  end
end
