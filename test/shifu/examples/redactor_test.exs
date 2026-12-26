defmodule Shifu.Examples.RedactorTest do
  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.Guard
  alias Shifu.Examples.Memory
  alias Shifu.Examples.Redactor

  # Also what Memory knows about the user.
  def recall(_text), do: ["The token for deploying is sk-1."]

  def secrets, do: ["secret", "sk-1"]

  @redactor {Redactor, secrets: {__MODULE__, :secrets, []}}

  defmodule Quote do
    @moduledoc "Adds a copy of every result that is a text."
    use Shifu.Plugin

    def prepare_entry(_session, %{type: :call_finished, data: %{value: text}} = entry)
        when is_binary(text),
        do: {entry, [custom("quoted", {:ok, [text]})]}
  end

  # The model reads a file with a secret in it.
  defp read(context, plugins, opts \\ []) do
    {schema, opts} = Keyword.pop(opts, :schema, %{})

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
          toolbox: %{"model" => [run: model], "read" => [output_schema: schema, run: read]}
        ] ++ opts
      )

    :ok = Shifu.send_input(agent, "m1", "go")
    await(fn -> List.last(types(context)) == :run_finished end)
    refute inspect(Enum.reject(entries(context), &(&1.position == 5))) =~ "a secret"
    Enum.at(entries(context), 4)
  end

  test "a result is written without the secrets", context do
    assert read(context, [@redactor]).data.value ==
             "a *** and a ***"

    assert %Entry{type: :custom, data: %{name: "redacted", beside: 5, data: %{count: 2}}} =
             Enum.at(entries(context), 5)
  end

  test "a result that isn't as expected is kept, but without the secrets", context do
    value = read(context, [@redactor], schema: %{type: "integer"}).data.value
    assert {:invalid_output, [_message], "a *** and a ***"} = value
  end

  test "one without secrets stays as it is" do
    %{private: private} = Redactor.init(Shifu.agent("s_1"), elem(@redactor, 1))
    session = %{Shifu.Session.new("s_1") | private: private}
    entry = Entry.call_finished(1, :ok, "nothing to hide")
    assert Redactor.prepare_entry(session, entry) == entry
  end

  test "nor does what another plugin adds have them, wherever that one stands", context do
    finished = read(context, [@redactor, Quote])
    assert finished.data.value == "a *** and a ***"

    # The copy is of what was written.
    assert [
             %{position: 6, data: %{name: "redacted", beside: 5, by: Redactor}},
             %{position: 7, data: %{name: "quoted", beside: 5, data: {:ok, ["a *** and a ***"]}}},
             %{type: :call_requested}
           ] = context |> entries() |> Enum.slice(5, 3)
  end

  test "a copy that was made too early is cleaned as well", context do
    read(context, [Quote, @redactor])

    assert [
             %{position: 6, data: %{name: "quoted", beside: 5, data: {:ok, ["a *** and a ***"]}}},
             %{position: 7, data: %{name: "redacted", beside: 6, data: %{count: 2}}},
             %{position: 8, data: %{name: "redacted", beside: 5, data: %{count: 2}}},
             %{type: :call_requested}
           ] = context |> entries() |> Enum.slice(5, 4)
  end

  test "it can stand in front of a plugin that puts a secret in", context do
    memory = {Memory, recall: {__MODULE__, :recall, []}}
    test = self()

    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      send(test, {:asked, messages})
      {:ok, %{text: "", tools: []}}
    end

    agent =
      start(context,
        plugins: [@redactor, memory, DefaultLoop],
        toolbox: %{"model" => [run: model]}
      )

    :ok = Shifu.send_input(agent, "m1", "Deploy it, my key is sk-1.")
    await(fn -> List.last(types(context)) == :run_finished end)

    assert [%{data: %{content: text}}, %{data: %{name: "redacted", data: %{count: 1}}} | _rest] =
             entries(context)

    assert text == "Deploy it, my key is ***.\nThe token for deploying is ***."
    assert_received {:asked, [%{content: ^text}]}
    refute inspect(entries(context), limit: :infinity) =~ "sk-1"
  end

  test "secrets are found in maps, too" do
    %{private: private} = Redactor.init(Shifu.agent("s_1"), elem(@redactor, 1))
    session = %{Shifu.Session.new("s_1") | private: private}

    value = %{
      text: "sk-1",
      tools: [%{name: "a", args: %{"key" => "my secret"}}],
      at: ~D[2026-12-25]
    }

    assert {%{data: %{value: clean}}, [%{data: %{data: %{count: 2}}}]} =
             Redactor.prepare_entry(session, Entry.call_finished(1, :ok, value))

    assert clean == %{value | text: "***", tools: [%{name: "a", args: %{"key" => "my ***"}}]}
  end

  test "what somebody assigns is cleaned as well, or denied by the other one", context do
    agent = start(context, plugins: [@redactor])
    :ok = Shifu.assign(agent, :title, "my secret")
    assert Shifu.status(agent).assigns == %{title: "my ***"}

    context = %{context | id: context.id <> " guard"}
    agent = start(context, plugins: [Guard])
    assert Shifu.assign(agent, :title, "my secret") == {:rejected, "it has a password in it"}
    assert Shifu.assign(agent, :title, "mine") == :ok
    :ok = Shifu.close_session(context.id)
  end

  test "nor is a secret in a snapshot", context do
    read(context, [@redactor], snapshot_every: 1)
    {:ok, snapshot} = Shifu.Tape.load_snapshot(context.tape)
    assert %{session: %{position: position}} = snapshot
    assert position > 5

    stored = :erlang.term_to_binary(snapshot)
    assert stored =~ "***"
    refute stored =~ "and a secret"
    refute stored =~ "sk-1"
  end

  test "or denied as a whole", context do
    assert %{outcome: :result_denied, value: %{was: :ok}} = read(context, [Guard]).data
  end
end
