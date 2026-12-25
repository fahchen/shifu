Code.require_file("support/print_tape.exs", __DIR__)

defmodule Shifu.Examples.ApprovalDemo do
  @moduledoc "A scripted model and a simulated deployment tool."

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
      run: &answer/2
    }

    deploy = %Tool{
      name: "deploy",
      input_schema: %{},
      output_schema: %{},
      run: fn _args, _context -> {:ok, "Deployment simulated"} end
    }

    %{tools: [model, deploy]}
  end

  defp answer(_args, %{session: %{assigns: %{messages: messages}}}) do
    case List.last(messages) do
      %{role: :user} -> {:ok, %{text: nil, tools: [%{name: "deploy", args: %{}}]}}
      %{role: :tool, content: {:ok, result}} -> {:ok, %{text: result, tools: []}}
    end
  end
end

alias Shifu.DefaultLoop
alias Shifu.Entry
alias Shifu.Examples.Approval
alias Shifu.Examples.ApprovalDemo
alias Shifu.Examples.PrintTape
alias Shifu.Tape

{:ok, server} = Tape.Memory.start_link([])
id = "approval-demo"

{:ok, agent} =
  Shifu.start_session(
    id: id,
    tape: {Tape.Memory, server: server},
    plugins: [Approval, ApprovalDemo, DefaultLoop]
  )

:ok = Shifu.subscribe(agent)
:ok = Shifu.send_input(agent, "deploy", "Deploy the application")

request =
  Enum.find_value(1..400, fn _attempt ->
    Process.sleep(5)

    Enum.find(Shifu.status(agent).held, &(&1.reason == :needs_approval))
  end)

%{entry: %{data: data}} = request
decision = Map.take(data, [:source, :args])

# Show why the deploy waits and how the application authorizes it.
# credo:disable-for-next-line Credo.Check.Warning.IoInspect
IO.inspect(decision, label: "Deploy held for approval. Approving")
:ok = Shifu.append(agent, "approve", Entry.custom("approved", decision))

:ok = PrintTape.run(id)
:ok = Shifu.close_session(id)
