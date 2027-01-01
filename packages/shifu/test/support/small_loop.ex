defmodule Shifu.SmallLoop do
  @moduledoc """
  A loop for the tests of the kernel, which has none of its own: it asks the tool `"model"`,
  runs the tools that the answer names, and asks again with their results.

  `assigns.messages` is the conversation, oldest first, and `assigns.conclusion` the text of
  the last answer. What a test needs beyond that is a matter of `shifu_plugins`.
  """

  use Shifu.Plugin, on_crash: :fail_run

  alias Shifu.Entry

  @model "model"

  @impl Shifu.Plugin
  def init(_thread, _opts) do
    private = %{todo: [], news?: false, asked?: false, failed: nil}
    %{private: private, required_tools: [@model]}
  end

  @impl Shifu.Plugin
  def propose(%{run: nil, private: private}), do: if(private.news?, do: :run, else: :pass)

  def propose(%{private: private, plugin: me} = session) do
    cond do
      private.todo != [] -> {:ok, private.todo}
      busy?(session) -> {:wait, :calls}
      private.failed != nil -> {:fail, private.failed}
      private.news? and not private.asked? -> {:ok, [call(@model, %{}, source: me)]}
      true -> :pass
    end
  end

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :input_received, data: data} = entry),
    do: session |> say(entry, %{role: :user, content: data.content}) |> keep(news?: true)

  def apply_entry(session, %{type: :run_started, data: %{kind: kind}}),
    do: keep(session, asked?: kind == :call, failed: nil)

  def apply_entry(%{plugin: me} = session, %{type: :call_requested, data: data}) do
    todo = Enum.reject(session.private.todo, &(&1.data.source == data.source))
    session = keep(session, todo: todo)

    if data.tool == @model and data.source == me,
      do: keep(session, asked?: true, news?: false),
      else: session
  end

  def apply_entry(session, %{type: :call_deferred, data: data} = entry) do
    call = session.calls[data.call_id]

    told? = &match?(%{source: source, content: {:running, _note}} when source == call.source, &1)

    if asked_by_model?(call) and not Enum.any?(session.assigns.messages, told?),
      do: session |> reply(entry, call, {:running, data.meta[:note]}) |> keep(news?: true),
      else: session
  end

  def apply_entry(%{plugin: me} = session, %{type: :call_finished, data: data} = entry) do
    case session.calls[data.call_id] do
      %{tool: @model, source: ^me} = call -> answered(session, call, entry)
      %{source: {:call, _holder}} -> session
      call -> finished(session, call, entry)
    end
  end

  # Somebody else has had a fork do something.
  def apply_entry(session, %{type: :fork_reported, data: %{at: {fork, _number}} = data} = entry) do
    call = %{tool: "fork", source: {:fork, fork}}
    reply(session, entry, call, {data.outcome, data.value})
  end

  def apply_entry(session, %{type: :run_restarted} = entry), do: lost(session, entry)

  def apply_entry(session, %{type: :run_finished, data: %{status: status}} = entry)
      when status != :completed,
      do: session |> lost(entry) |> drop(entry)

  def apply_entry(session, %{type: :thread_rewound} = entry), do: drop(session, entry)

  def apply_entry(session, %{type: :fork_started} = entry),
    do: session |> drop(entry) |> assign(:conclusion, nil)

  defp answered(session, _call, %{data: %{outcome: :ok, value: answer}} = entry) do
    answer = Map.merge(%{text: nil, tools: []}, answer)

    asked_for =
      for {tool, index} <- Enum.with_index(answer.tools, 1),
          do: call(tool.name, tool.args, source: {Entry.position(entry), index})

    session
    |> say(entry, %{role: :assistant, content: answer})
    |> assign(:conclusion, answer.text)
    |> keep(todo: asked_for)
  end

  defp answered(session, _call, %{data: %{outcome: :cancelled}}), do: session

  defp answered(session, _call, entry),
    do: keep(session, failed: {:model_failed, entry.data.value})

  # What was cut off has no entry of its own.
  defp lost(session, entry),
    do: entry |> lost_calls(session) |> Enum.reduce(session, &apply_entry(&2, &1))

  # The line goes on from where that was open, and only a call of its model needs a result.
  defp finished(session, call, %{data: %{outcome: :cancelled, value: left}} = entry)
       when left in [:forked, :rewound] do
    if asked_by_model?(call) and call.mode == :foreground,
      do: reply(session, entry, call, {:cancelled, left}),
      else: session
  end

  defp finished(session, call, %{data: data} = entry) do
    session = reply(session, entry, call, {data.outcome, data.value})
    if wakes?(call, data), do: keep(session, news?: true), else: session
  end

  # The model hears of all of them, and is asked because of its own, or if the application says
  # so.
  defp wakes?(%{mode: :background, stopping: true}, _data), do: false
  defp wakes?(%{mode: :background}, %{outcome: :unknown, value: :restarted}), do: false
  defp wakes?(%{source: {:app, _id}, meta: meta}, _data), do: meta[:wake] == true
  defp wakes?(%{meta: meta}, _data), do: meta[:wake] != false

  # What was still to be done isn't any more, and models want a result for every tool.
  defp drop(session, entry) do
    session.private.todo
    |> Enum.reduce(session, &reply(&2, entry, &1.data, {:cancelled, nil}))
    |> keep(todo: [], news?: false)
  end

  defp asked_by_model?(%{source: {{_line, _number}, _index}}), do: true
  defp asked_by_model?(_call), do: false

  # Whoever has a fork go on needs its line, and to know what it has lost.
  defp reply(session, entry, %{tool: name, source: source}, content) do
    meta = entry.data.meta
    line = if meta[:fork], do: "line #{inspect(meta[:fork])}"
    lost = if meta[:lost] not in [nil, []], do: "lost: #{inspect(meta[:lost])}"
    note = Enum.join(Enum.reject([line, lost], &is_nil/1), ", ")
    message = %{role: :tool, source: source, name: name, content: content, note: note}
    say(session, entry, message)
  end

  defp say(session, entry, message) do
    message = Map.put(message, :position, Entry.position(entry))
    messages = Map.get(session.assigns, :messages, [])
    assign(session, :messages, Enum.concat(messages, [message]))
  end

  defp keep(session, changes),
    do:
      Enum.reduce(changes, session, fn {key, value}, session ->
        put_private(session, key, value)
      end)
end
