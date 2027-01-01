defmodule Shifu.Examples.ForkDemo do
  @moduledoc "A scripted model that answers with what it was told last."

  use Shifu.Plugin

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Tool

  @impl Shifu.Plugin
  def init(_thread, _opts) do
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
        %{role: :tool, content: {:ok, result}} -> "The fork says: #{result}"
      end

    {:ok, %{text: text, tools: []}}
  end
end

defmodule Shifu.Examples.ForkPrinter do
  @moduledoc "Prints the entries of all lines until the main line has answered the fork."

  @spec run(String.t(), boolean()) :: :ok
  def run(id, returned? \\ false) do
    receive do
      {:shifu, ^id, {:entry, entry}} ->
        # Show the persisted entries to the person running the example.
        # credo:disable-for-next-line Credo.Check.Warning.IoInspect
        IO.inspect(entry.data, label: "#{entry.line} #{entry.number} #{entry.type}")

        run(id, returned? or match?(%{line: "main", data: %{value: "Done: " <> _rest}}, entry))

      # It was idle before, while the fork worked.
      {:shifu, ^id, {:notice, {:idle, "main"}}} ->
        if returned?, do: :ok, else: run(id, returned?)
    after
      5_000 -> raise "Session did not finish"
    end
  end
end

alias Shifu.Plugins.DefaultLoop
alias Shifu.Examples.ForkDemo
alias Shifu.Examples.ForkPrinter
alias Shifu.Tape

{:ok, server} = Tape.Memory.start_link([])
id = "fork-demo"

{:ok, session} =
  Shifu.start_session(
    id: id,
    tape: {Tape.Memory, server: server},
    plugins: [ForkDemo, DefaultLoop]
  )

:ok = Shifu.subscribe(session)

# The fork works while the main line stays free. Its last answer comes back as
# the result of a call. With `wake: true` the model of the main line is asked about it,
# and otherwise hears of it with its next request.
{:ok, _ref} = Shifu.fork(session, "count the tests", id: "count", meta: %{wake: true})
:ok = ForkPrinter.run(id)
:ok = Shifu.close_session(id)
