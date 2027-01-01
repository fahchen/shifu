Code.require_file("support/print_tape.exs", __DIR__)

defmodule Shifu.Examples.DemoModel do
  @moduledoc "A deterministic model for this example."

  use Shifu.Plugin

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Tool

  @impl Shifu.Plugin
  def init(_thread, _opts) do
    model = %Tool{
      name: "model",
      internal: true,
      output_schema: DefaultLoop.answer_schema(),
      run: fn _args, _context -> {:ok, %{text: "Hello from Shifu!", tools: []}} end
    }

    %{tools: [model]}
  end
end

alias Shifu.Plugins.DefaultLoop
alias Shifu.Entry
alias Shifu.Examples.DemoModel
alias Shifu.Examples.Pause
alias Shifu.Examples.PrintTape
alias Shifu.Tape

{:ok, server} = Tape.Memory.start_link([])
id = "pause-demo"

{:ok, session} =
  Shifu.start_session(
    id: id,
    tape: {Tape.Memory, server: server},
    plugins: [Pause, DemoModel, DefaultLoop]
  )

:ok = Shifu.subscribe(session)
:ok = Shifu.append(session, "pause", Entry.custom_recorded("paused", nil))
{:ok, ref} = Shifu.push(session, {:user, "Say hello"})
:ok = Shifu.await_reply(ref)

held =
  Enum.find(1..400, fn _attempt ->
    Process.sleep(5)
    match?(%{held: [%{reason: :paused}]}, Shifu.status(session))
  end)

unless held, do: raise("Expected the model call to be paused")
# The runnable example reports the pause to the person running it.
# credo:disable-for-next-line Credo.Check.Refactor.IoPuts
IO.puts("Model call paused. Resuming now.")
:ok = Shifu.append(session, "resume", Entry.custom_recorded("resumed", nil))

:ok = PrintTape.run(id)
:ok = Shifu.close_session(id)
