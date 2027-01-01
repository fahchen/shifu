defmodule Shifu.Examples.RedactorTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.Examples.Guard
  alias Shifu.Examples.Memory
  alias Shifu.Examples.Redactor
  alias Shifu.Plugins.DefaultLoop

  # Also what Memory knows about the user.
  def recall(_text), do: ["The token for deploying is sk-1."]

  def secrets, do: ["secret", "sk-1"]
  def no_secrets, do: []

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

    session =
      start(
        context,
        [
          plugins: Enum.concat(plugins, [DefaultLoop]),
          toolbox: %{"model" => [run: model], "read" => [output_schema: schema, run: read]}
        ] ++ opts
      )

    :ok = send_and_wait(session, "m1", "go")
    await_idle(context)
    refute inspect(Enum.reject(entries(context), &(&1.number == 7))) =~ "a secret"
    Enum.at(entries(context), 5)
  end

  test "a result is written without the secrets", context do
    assert read(context, [@redactor]).data.value ==
             "a *** and a ***"

    assert %Entry{
             type: :custom_recorded,
             data: %{name: "redacted", beside: {"main", 7}, data: %{count: 2}}
           } =
             Enum.at(entries(context), 6)
  end

  test "a result that isn't as expected is kept, but without the secrets", context do
    value = read(context, [@redactor], schema: %{type: "integer"}).data.value
    assert {:invalid_output, [_message], "a *** and a ***"} = value
  end

  test "one without secrets stays as it is" do
    %{private: private} = Redactor.init(Shifu.thread("s_1"), elem(@redactor, 1))
    session = %{Shifu.Session.new("s_1") | private: private}
    entry = Entry.call_finished({"main", 1}, :ok, "nothing to hide")
    assert Redactor.prepare_entry(session, entry) == entry
  end

  test "nor does what another plugin adds have them, wherever that one stands", context do
    finished = read(context, [@redactor, Quote])
    assert finished.data.value == "a *** and a ***"

    # The copy is of what was written.
    assert [
             %{number: 8, data: %{name: "redacted", beside: {"main", 7}, by: Redactor}},
             %{
               number: 9,
               data: %{name: "quoted", beside: {"main", 7}, data: {:ok, ["a *** and a ***"]}}
             },
             %{type: :run_finished}
           ] = context |> entries() |> Enum.slice(6, 3)
  end

  test "a copy that was made too early is cleaned as well", context do
    read(context, [Quote, @redactor])

    assert [
             %{
               number: 8,
               data: %{name: "quoted", beside: {"main", 7}, data: {:ok, ["a *** and a ***"]}}
             },
             %{number: 9, data: %{name: "redacted", beside: {"main", 8}, data: %{count: 2}}},
             %{number: 10, data: %{name: "redacted", beside: {"main", 7}, data: %{count: 2}}},
             %{type: :run_finished}
           ] = context |> entries() |> Enum.slice(6, 4)
  end

  test "it can stand in front of a plugin that puts a secret in", context do
    memory = {Memory, recall: {__MODULE__, :recall, []}}
    test = self()

    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      send(test, {:asked, messages})
      {:ok, %{text: "", tools: []}}
    end

    session =
      start(context,
        plugins: [@redactor, memory, DefaultLoop],
        toolbox: %{"model" => [run: model]}
      )

    :ok = send_and_wait(session, "m1", "Deploy it, my key is sk-1.")
    await_idle(context)

    assert [%{data: %{content: text}}, %{data: %{name: "redacted", data: %{count: 1}}} | _rest] =
             context |> entries() |> without_runs()

    assert text == "Deploy it, my key is ***.\nThe token for deploying is ***."
    assert_received {:asked, [%{content: ^text}]}
    refute inspect(entries(context), limit: :infinity) =~ "sk-1"
  end

  test "secrets are found in maps, too" do
    %{private: private} = Redactor.init(Shifu.thread("s_1"), elem(@redactor, 1))
    session = %{Shifu.Session.new("s_1") | private: private}

    value = %{
      text: "sk-1",
      tools: [%{name: "a", args: %{"key" => "my secret"}}],
      at: ~D[2026-12-25]
    }

    assert {%{data: %{value: clean}}, [%{data: %{data: %{count: 2}}}]} =
             Redactor.prepare_entry(session, Entry.call_finished({"main", 1}, :ok, value))

    assert clean == %{value | text: "***", tools: [%{name: "a", args: %{"key" => "my ***"}}]}
  end

  defmodule Account do
    @moduledoc false
    defstruct [:name, :token]
  end

  test "secrets are found in structs, too, and without any nothing is looked for" do
    session = &%{private: %{secrets: {__MODULE__, &1, []}}}
    account = %Account{name: "a", token: "sk-1"}
    entry = Entry.call_finished({"main", 1}, :ok, [account])

    assert Redactor.revise_entry(session.(:secrets), entry).data.value ==
             [%Account{name: "a", token: "***"}]

    assert Redactor.revise_entry(session.(:no_secrets), entry) == entry
  end

  test "a secret at the end of a long result is found by the other one" do
    entry = Entry.call_finished({"main", 1}, :ok, String.duplicate("a", 5_000) <> "secret")
    assert Guard.check_entry(nil, entry) == {:deny, "it has a password in it"}
  end

  test "what somebody assigns is cleaned as well, or denied by the other one", context do
    session = start(context, plugins: [@redactor])
    :ok = Shifu.assign(session, :title, "my secret")
    assert Shifu.status(session).assigns == %{title: "my ***"}

    context = %{context | id: context.id <> " guard"}
    session = start(context, plugins: [Guard])
    assert Shifu.assign(session, :title, "my secret") == {:rejected, "it has a password in it"}
    assert Shifu.assign(session, :title, "mine") == :ok
    :ok = Shifu.close_session(context.id)
  end

  defmodule Search do
    @moduledoc "Proposes one of everything that a plugin may, with a secret in the metadata."
    use Shifu.Plugin

    @meta %{channel: "C1", from: %{token: "sk-1"}}

    @impl Shifu.Plugin
    def propose(session) do
      case session.number do
        # The Run, the input and the note about it
        4 -> {:ok, [call("search", %{}, Map.to_list(@meta))]}
        _other -> :pass
      end
    end

    @doc "What it sends along."
    def meta, do: @meta
  end

  test "metadata is cleaned as well, whatever it comes with", context do
    wait = fn _args, _context -> receive do: (:never -> :ok) end
    toolbox = %{"search" => [run: wait]}
    session = start(context, plugins: [@redactor, Search], toolbox: toolbox)

    :ok = send_and_wait(session, "m1", "hi", Search.meta())
    await(fn -> length(entries(context)) == 5 end)
    :ok = Shifu.background(session, {"main", 5}, Search.meta())
    await(fn -> :run_finished in types(context) end)
    :ok = Shifu.append(session, "c1", Entry.custom_recorded("note", nil, meta: Search.meta()))

    written = for %{data: %{by: Redactor}} = entry <- entries(context), do: entry
    others = entries(context) -- written

    assert Enum.map(others, & &1.type) ==
             [
               :run_started,
               :input_received,
               :call_requested,
               :call_deferred,
               :run_finished,
               :custom_recorded
             ]

    for entry <- without_runs(others),
        do: assert(entry.data.meta == %{channel: "C1", from: %{token: "***"}})

    assert Enum.map(written, & &1.data.data) == List.duplicate(%{count: 1}, 4)
  end

  test "nor is a secret in a snapshot", context do
    read(context, [@redactor], snapshot_every: 1)
    {:ok, snapshot} = Shifu.Tape.load_snapshot(context.tape, "main")
    assert %{number: number} = snapshot
    assert number > 5

    stored = :erlang.term_to_binary(snapshot)
    assert stored =~ "***"
    refute stored =~ "and a secret"
    refute stored =~ "sk-1"
  end

  test "or denied as a whole", context do
    assert %{outcome: :result_denied, value: %{was: :ok}} = read(context, [Guard]).data
  end
end
