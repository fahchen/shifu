defmodule Shifu.Examples.ForkDemo do
  @moduledoc "A scripted model that answers with what it was told last."

  use Shifu.Plugin

  alias Shifu.DefaultLoop
  alias Shifu.Tool

  @impl Shifu.Plugin
  def init(_agent, _opts) do
    model = %Tool{
      name: "model",
      internal: true,
      output_schema: DefaultLoop.answer_schema(),
      run: &answer/2
    }

    %{tools: [model]}
  end

  defp answer(_args, %{session: %{assigns: %{messages: messages}}}) do
    text =
      case List.last(messages) do
        %{role: :user, content: content} -> "Done: #{content}"
        %{role: :tool, content: {:ok, result}} -> "The branch says: #{result}"
      end

    {:ok, %{text: text, tools: []}}
  end
end

defmodule Shifu.Examples.ForkPrinter do
  @moduledoc "Prints the entries of all lines until the main line has answered the branch."

  @spec run(String.t(), boolean()) :: :ok
  def run(id, returned? \\ false) do
    receive do
      {:shifu, ^id, {:entry, entry}} ->
        line = entry.branch || "main"

        # Show the persisted entries to the person running the example.
        # credo:disable-for-next-line Credo.Check.Warning.IoInspect
        IO.inspect(entry.data, label: "#{entry.position} #{line} #{entry.type}")

        case entry do
          %{type: :run_finished, branch: nil} when returned? -> :ok
          %{type: :call_finished, branch: nil, data: %{value: "Done: " <> _rest}} -> run(id, true)
          _other -> run(id, returned?)
        end
    after
      5_000 -> raise "Session did not finish"
    end
  end
end

alias Shifu.DefaultLoop
alias Shifu.Examples.ForkDemo
alias Shifu.Examples.ForkPrinter
alias Shifu.Tape

{:ok, server} = Tape.Memory.start_link([])
id = "fork-demo"

{:ok, agent} =
  Shifu.start_session(
    id: id,
    tape: {Tape.Memory, server: server},
    plugins: [ForkDemo, DefaultLoop]
  )

:ok = Shifu.subscribe(agent)

# The branch works while the main line stays free. Its last answer comes back as
# the result of a call, which the model of the main line then hears of.
:ok = Shifu.fork(agent, "count the tests", id: "count")
:ok = ForkPrinter.run(id)
:ok = Shifu.close_session(id)
