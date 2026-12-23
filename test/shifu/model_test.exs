defmodule Shifu.ModelTest do
  use ExUnit.Case, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Executor.Context
  alias Shifu.Fold
  alias Shifu.Model

  defmodule Provider do
    @behaviour Shifu.Model.Provider

    @impl Shifu.Model.Provider
    def request(request, emit, opts) do
      emit.({:text, "hel"})
      emit.({:text, "lo"})
      {:ok, %{text: "hello", tools: [], request: request, opts: opts}}
    end
  end

  @tools [%{name: "search", description: "Searches the code."}]

  test "gives the provider the parameters and the conversation" do
    assert {:ok, answer} = run(provider: Provider)
    assert answer.opts == []

    assert answer.request == %{
             params: %{model: "large"},
             system: nil,
             tools: [],
             turns: [{:user, "hi"}]
           }
  end

  test "gives the provider its options, the instructions and the tools" do
    assert {:ok, answer} = run(provider: {Provider, url: "x"}, system: "Be brief.", tools: @tools)
    assert %{opts: [url: "x"], request: %{system: "Be brief.", tools: @tools}} = answer
  end

  test "can take the instructions and tools from the Session" do
    assert {:ok, %{request: request}} =
             run(
               provider: Provider,
               system: &"This is #{&1.id}.",
               tools: &Enum.take(@tools, &1.position)
             )

    assert %{system: "This is s_1.", tools: @tools} = request
  end

  test "streams the answer and says where it starts" do
    {:ok, _answer} = run(provider: Provider)
    assert_received {:emitted, :started}
    assert_received {:emitted, {:text, "hel"}}
    assert_received {:emitted, {:text, "lo"}}
  end

  test "names options it doesn't know, but not their values" do
    assert run(provider: Provider, api_key: "secret") == {:error, {:unknown_options, [:api_key]}}
    assert run([]) == {:error, {:missing_option, :provider}}
    refute_received {:emitted, _output}
  end

  test "can be asked again and stopped at any time" do
    assert Model.recover(%{}, nil, context([])) == :retry
    assert Model.cancel(nil, context([])) == :cancelled
  end

  describe "in the default loop" do
    @model [provider: {Provider, url: "x"}]

    test "is there if it has options" do
      assert DefaultLoop.executors(request: %{}, model: @model) == %{"model" => {Model, @model}}
      assert DefaultLoop.executors(request: %{}) == %{}
    end

    test "keeps its options out of the state, which is stored" do
      assert Fold.new([{DefaultLoop, model: @model}]) == Fold.new([DefaultLoop])
    end
  end

  defp run(opts), do: Model.run(%{model: "large"}, context(opts))

  defp context(opts) do
    session =
      Fold.apply_entries(Fold.new([DefaultLoop]), [DefaultLoop], [
        Entry.input_received("m1", "hi")
      ])

    test = self()

    %Context{
      session_id: "s_1",
      call_id: 2,
      agent: self(),
      session: session,
      opts: opts,
      emit: fn output ->
        send(test, {:emitted, output})
        :ok
      end
    }
  end
end
