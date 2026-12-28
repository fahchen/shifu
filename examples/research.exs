defmodule Shifu.Examples.ResearchDemo do
  @moduledoc """
  A scripted model that has three branches look up three things at once, and
  answers from what they found.
  """

  use Shifu.Plugin

  alias Shifu.DefaultLoop
  alias Shifu.Tool

  @topics ["Elixir", "Erlang", "OTP"]

  @facts %{
    "Elixir" => "runs on the Erlang VM",
    "Erlang" => "was made for telephone switches",
    "OTP" => "has the supervisors"
  }

  @impl Shifu.Plugin
  def init(_agent, _opts) do
    model = %Tool{
      name: "model",
      internal: true,
      output_schema: DefaultLoop.answer_schema(),
      run: &answer/2
    }

    lookup = %Tool{
      name: "lookup",
      input_schema: %{type: "object", properties: %{topic: %{type: "string"}}},
      run: fn %{"topic" => topic}, _context -> {:ok, Map.fetch!(@facts, topic)} end
    }

    %{tools: [model, lookup]}
  end

  defp answer(_args, %{session: %{assigns: %{messages: messages}}}) do
    case List.last(messages) do
      # The main line: one branch for each topic.
      %{role: :user, content: "Research" <> _question} ->
        ask(for topic <- @topics, do: %{name: "fork", args: %{"task" => topic}})

      # A branch, which has the conversation so far and then its task.
      %{role: :user, content: topic} ->
        ask([%{name: "lookup", args: %{"topic" => topic}}])

      %{role: :tool, name: "lookup", content: {:ok, fact}, source: _source} ->
        say(fact)

      # The main line again, with a conclusion from each branch.
      %{role: :tool, name: "fork"} ->
        facts = messages |> found() |> Enum.sort()
        say(Enum.map_join(facts, "\n", &"- #{&1}"))
    end
  end

  # What the branches of the main line concluded with. A branch has them as cancelled.
  defp found(messages),
    do: for(%{role: :tool, name: "fork", content: {:ok, fact}} <- messages, do: fact)

  defp ask(tools), do: {:ok, %{text: nil, tools: tools}}
  defp say(text), do: {:ok, %{text: text, tools: []}}
end

defmodule Shifu.Examples.ResearchPrinter do
  @moduledoc "Prints the entries of all lines until the Run of the main line ends."

  @spec run(String.t()) :: :ok
  def run(id) do
    receive do
      {:shifu, ^id, {:entry, entry}} ->
        line = entry.branch || "main"

        # Show the persisted entries to the person running the example.
        # credo:disable-for-next-line Credo.Check.Warning.IoInspect
        IO.inspect(entry.data, label: "#{entry.position} #{line} #{entry.type}")

        if entry.type == :run_finished and entry.branch == nil, do: :ok, else: run(id)
    after
      5_000 -> raise "Session did not finish"
    end
  end
end

alias Shifu.Branching
alias Shifu.DefaultLoop
alias Shifu.Examples.ResearchDemo
alias Shifu.Examples.ResearchPrinter
alias Shifu.Tape

{:ok, server} = Tape.Memory.start_link([])
id = "research-demo"

{:ok, agent} =
  Shifu.start_session(
    id: id,
    tape: {Tape.Memory, server: server},
    plugins: [Branching, ResearchDemo, DefaultLoop]
  )

:ok = Shifu.subscribe(agent)
{:ok, ref} = Shifu.send_input(agent, "research", "Research Elixir, Erlang and OTP")
:ok = Shifu.await_reply(ref)

:ok = ResearchPrinter.run(id)
:ok = Shifu.close_session(id)
