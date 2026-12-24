defmodule Shifu.Examples.RedactorTest do
  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.Guard
  alias Shifu.Examples.Redactor

  def secrets, do: ["secret", "sk-1"]

  @redactor {Redactor, secrets: {__MODULE__, :secrets, []}}

  # The model reads a file with a secret in it.
  defp read(context, plugins, opts \\ []) do
    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      tools = if length(messages) == 1, do: [%{name: "read", args: %{}}], else: []
      {:ok, %{text: "", tools: tools}}
    end

    read = fn _args, _context -> {:ok, "a secret and a secret"} end

    agent =
      start(
        context,
        [
          plugins: Enum.concat(plugins, [DefaultLoop]),
          toolbox: %{"model" => [run: model], "read" => [run: read]}
        ] ++ opts
      )

    :ok = Shifu.send_input(agent, "m1", "go")
    await(fn -> List.last(types(context)) == :run_finished end)
    refute inspect(Enum.reject(entries(context), &(&1.position == 5))) =~ "a secret"
    Enum.at(entries(context), 4)
  end

  test "a result is written without the secrets", context do
    assert read(context, [@redactor]).data.value ==
             "a [secret] and a [secret]"

    assert %Entry{type: :custom, data: %{name: "redacted", beside: 5, data: %{count: 2}}} =
             Enum.at(entries(context), 5)
  end

  test "one without secrets stays as it is" do
    %{private: private} = Redactor.init(Shifu.agent("s_1"), elem(@redactor, 1))
    session = %{Shifu.Session.new("s_1") | private: private}
    entry = Entry.call_finished(1, :ok, "nothing to hide")
    assert Redactor.prepare_entry(session, entry) == entry
  end

  test "nor is a secret in a snapshot", context do
    read(context, [@redactor], snapshot_every: 1)
    {:ok, snapshot} = Shifu.Tape.load_snapshot(context.tape)
    assert %{session: %{position: position}} = snapshot
    assert position > 5

    stored = :erlang.term_to_binary(snapshot)
    assert stored =~ "[secret]"
    refute stored =~ "and a secret"
    refute stored =~ "sk-1"
  end

  test "or denied as a whole", context do
    assert %{outcome: :result_denied, value: %{was: :ok}} = read(context, [Guard]).data
  end
end
