Code.require_file("support/print_tape.exs", __DIR__)

defmodule Shifu.Examples.CompactionDemo do
  @moduledoc "A scripted model that repeats what it is sent, and one that sums it up."

  use Shifu.Plugin

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Tool

  @impl Shifu.Plugin
  def init(_thread, _opts) do
    model = %Tool{
      name: "model",
      internal: true,
      output_schema: DefaultLoop.answer_schema(),
      run: fn _args, %{session: %{assigns: %{messages: messages}}} ->
        {:ok, %{text: "I was sent #{length(messages)} messages", tools: []}}
      end
    }

    %{tools: [model]}
  end

  @doc "In a real application this asks a model. The last message is the prompt."
  @spec summarize([DefaultLoop.message()]) :: {:ok, String.t()}
  def summarize(messages) do
    said = for %{role: :user, content: text} <- Enum.drop(messages, -1), do: text
    {:ok, "The user said: " <> Enum.join(said, ", ")}
  end
end

alias Shifu.Examples.Compaction
alias Shifu.Examples.CompactionDemo
alias Shifu.Examples.PrintTape
alias Shifu.Plugins.DefaultLoop
alias Shifu.Tape

{:ok, server} = Tape.Memory.start_link([])
id = "compaction-demo"

# Tiny limits, so that a few messages are too many. The last two stay as they are.
compaction = {Compaction, summarize: &CompactionDemo.summarize/1, max_tokens: 150, keep: 2}

{:ok, session} =
  Shifu.start_session(
    id: id,
    tape: {Tape.Memory, server: server},
    plugins: [compaction, CompactionDemo, DefaultLoop]
  )

:ok = Shifu.subscribe(session)

for text <- ["one", "two", "three", "four"] do
  {:ok, ref} = Shifu.push(session, {:user, text})
  :ok = Shifu.await_reply(ref)
  :ok = PrintTape.run(id)
end

# Everything is still on the Tape. This is what the model gets from now on.
# credo:disable-for-next-line Credo.Check.Warning.IoInspect
IO.inspect(Shifu.status(session).assigns.messages, label: "Messages")
:ok = Shifu.close_session(id)
