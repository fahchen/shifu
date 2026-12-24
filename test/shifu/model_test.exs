defmodule Shifu.ModelTest do
  use ExUnit.Case, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Fold
  alias Shifu.Model
  alias Shifu.Tool

  defmodule Provider do
    @behaviour Shifu.Model.Provider

    @impl Shifu.Model.Provider
    def init(opts), do: Map.new(opts)

    @impl Shifu.Model.Provider
    def request(request, emit, config) do
      emit.({:text, "hel"})
      emit.({:text, "lo"})
      {:ok, %{text: "hello", tools: [], request: request, config: config}}
    end
  end

  describe "tool/1" do
    test "gives the provider the parameters and the conversation" do
      assert {:ok, answer} = run(provider: Provider)
      assert answer.config == %{}

      assert answer.request == %{
               params: %{model: "large"},
               system: nil,
               tools: [
                 %{name: "read", description: nil, schema: %{type: "object"}},
                 %{name: "search", description: "Searches.", schema: %{type: "object"}}
               ],
               turns: [{:user, "hi"}]
             }
    end

    test "gives the provider its options, and the instructions" do
      assert {:ok, answer} = run(provider: {Provider, url: "x"}, system: "Be brief.")
      assert %{config: %{url: "x"}, request: %{system: "Be brief."}} = answer

      assert {:ok, %{request: %{system: "This is s_1."}}} =
               run(provider: Provider, system: &"This is #{&1.id}.")
    end

    test "works before there is a conversation" do
      assert {:ok, %{request: %{turns: []}}} = run([provider: Provider], [])
    end

    test "streams the answer and says where it starts" do
      {:ok, _answer} = run(provider: Provider)
      assert_received {:emitted, :started}
      assert_received {:emitted, {:text, "hel"}}
      assert_received {:emitted, {:text, "lo"}}
    end

    test "can run again, gives up its answer to a stop and isn't for the model" do
      assert %Tool{name: "model", recover: :retry, drop_on_stop: true, schema: nil} =
               tool = Model.tool(provider: Provider)

      assert tool.timeout == :infinity
      assert Model.tool(provider: Provider, timeout: 50).timeout == 50
    end

    test "names options it doesn't know, but not their values" do
      error =
        assert_raise ArgumentError, fn -> Model.tool(provider: Provider, api_key: "secret") end

      assert error.message == "unknown options for the model: [:api_key]"
      assert_raise ArgumentError, "the model needs a :provider", fn -> Model.tool([]) end
    end
  end

  describe "in the default loop" do
    test "is there if the loop has options for it, which stay out of the state" do
      assert %{tools: [tool], private: private} =
               DefaultLoop.init(self(), request: %{}, model: [provider: {Provider, url: "x"}])

      assert %Tool{name: "model"} = tool
      assert DefaultLoop.init(self(), request: %{}) == %{private: private}
    end
  end

  defp run(opts, entries \\ [Entry.input_received("m1", "hi")]) do
    session = Fold.apply_entries(Fold.new([DefaultLoop]), [DefaultLoop], entries)

    tools = %{
      "search" => %{description: "Searches.", schema: %{type: "object"}},
      "read" => %{description: nil, schema: %{type: "object"}}
    }

    test = self()

    context = %Tool.Context{
      session_id: "s_1",
      call_id: 2,
      agent: self(),
      session: %{session | tools: tools},
      emit: fn output ->
        send(test, {:emitted, output})
        :ok
      end
    }

    Model.tool(opts).run.(%{model: "large"}, context)
  end
end
