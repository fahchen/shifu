defmodule Shifu.Examples.DemoModel do
  @moduledoc "A deterministic model for this example."

  use Shifu.Plugin

  alias Shifu.DefaultLoop
  alias Shifu.Tool

  @impl Shifu.Plugin
  def init(_agent, _opts) do
    model = %Tool{
      name: "model",
      internal: true,
      input_schema: %{},
      output_schema: DefaultLoop.answer_schema(),
      run: fn _args, _context -> {:ok, %{text: "Hello from Shifu!", tools: []}} end
    }

    %{tools: [model]}
  end
end

alias Shifu.DefaultLoop
alias Shifu.Entry
alias Shifu.Examples.DemoModel
alias Shifu.Examples.Pause
alias Shifu.Tape

{:ok, server} = Tape.Memory.start_link([])
id = "pause-demo"

{:ok, agent} =
  Shifu.start_session(
    id: id,
    tape: {Tape.Memory, server: server},
    plugins: [Pause, DemoModel, DefaultLoop]
  )

:ok = Shifu.subscribe(agent)
:ok = Shifu.append(agent, "pause", Entry.custom("paused", nil))
:ok = Shifu.send_input(agent, "hello", "Say hello")

held =
  Enum.find(1..400, fn _attempt ->
    Process.sleep(5)
    match?(%{held: [%{reason: :paused}]}, Shifu.status(agent))
  end)

unless held, do: raise("Expected the model call to be paused")
# The runnable example reports the pause to the person running it.
# credo:disable-for-next-line Credo.Check.Refactor.IoPuts
IO.puts("Model call paused. Resuming now.")
:ok = Shifu.append(agent, "resume", Entry.custom("resumed", nil))

entries =
  Stream.repeatedly(fn ->
    receive do
      {:shifu, ^id, {:entry, entry}} -> entry
    after
      5_000 -> raise "Session did not finish"
    end
  end)

Enum.reduce_while(entries, nil, fn entry, _acc ->
  # Print the Tape so the person running the example can see the lifecycle.
  # credo:disable-for-next-line Credo.Check.Warning.IoInspect
  IO.inspect(entry.data, label: "#{entry.position} #{entry.type}")
  if entry.type == :run_finished, do: {:halt, :ok}, else: {:cont, nil}
end)

:ok = Shifu.close_session(id)
