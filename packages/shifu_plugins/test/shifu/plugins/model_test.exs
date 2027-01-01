defmodule Shifu.Plugins.ModelTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Fold
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model
  alias Shifu.Tool

  defmodule Provider do
    @behaviour Shifu.Plugins.Model.Provider

    @impl Shifu.Plugins.Model.Provider
    def init(opts), do: Map.new(opts)

    @impl Shifu.Plugins.Model.Provider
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
                 %{
                   name: "read",
                   description: nil,
                   input_schema: %{type: "object"},
                   output_schema: %{}
                 },
                 %{
                   name: "search",
                   description: "Searches.",
                   input_schema: %{type: "object"},
                   output_schema: %{type: "array"}
                 }
               ],
               messages: [{:user, "hi"}]
             }
    end

    test "gives the provider its options, and the instructions" do
      assert {:ok, answer} = run(provider: {Provider, url: "x"}, system: "Be brief.")
      assert %{config: %{url: "x"}, request: %{system: "Be brief."}} = answer

      assert {:ok, %{request: %{system: "This is s_1."}}} =
               run(provider: Provider, system: &"This is #{&1.id}.")
    end

    test "works before there is a conversation" do
      assert {:ok, %{request: %{messages: []}}} = run([provider: Provider], [])
    end

    test "streams the answer" do
      {:ok, _answer} = run(provider: Provider)
      assert_received {:emitted, {:text, "hel"}}
      assert_received {:emitted, {:text, "lo"}}
    end

    test "isn't for the model, and says what an answer looks like" do
      assert %Tool{name: "model", internal: true, background: false} =
               tool = Model.tool(provider: Provider)

      assert tool.output_schema == DefaultLoop.answer_schema()
      assert tool.timeout == :infinity
      assert Model.tool(provider: Provider, request_timeout: 50).timeout == 50
    end

    test "is sent again after 2, 4 and 8 seconds if nothing else is configured" do
      tool = Model.tool(provider: Provider)
      assert %{max_retries: 3, retry_delay: 2_000, max_retry_delay: 60_000, resend: true} = tool

      tool = Model.tool(provider: Provider, max_retries: 1, retry_delay: 5, max_retry_delay: 7)
      assert %{max_retries: 1, retry_delay: 5, max_retry_delay: 7, resend: true} = tool
    end

    test "names options it doesn't know, but not their values" do
      error =
        assert_raise ArgumentError, fn -> Model.tool(provider: Provider, api_key: "secret") end

      assert error.message == "unknown options for the model: [:api_key]"
      assert_raise ArgumentError, "the model needs a :provider", fn -> Model.tool([]) end
    end

    test "refuses options of the wrong type, and names only the option" do
      for {opts, message} <- [
            {[provider: "OpenAI"], ":provider has to be a module or {module, options}"},
            {[provider: {Provider, %{}}], ":provider has to be a module or {module, options}"},
            {[provider: Provider, system: 1],
             ":system has to be a string or a function of the Session"},
            {[provider: Provider, request_timeout: 0],
             ":request_timeout has to be :infinity or a positive integer"},
            {[provider: Provider, max_retries: -1],
             ":max_retries has to be a non-negative integer"},
            {[provider: Provider, retry_delay: "2"],
             ":retry_delay has to be a non-negative integer"},
            {[provider: Provider, max_retry_delay: 1.5],
             ":max_retry_delay has to be a non-negative integer"}
          ] do
        error = assert_raise ArgumentError, fn -> Model.tool(opts) end
        assert error.message == message
      end
    end
  end

  describe "as a plugin" do
    test "brings the tool, and keeps its options out of the state" do
      assert %{tools: [%Tool{name: "model"}]} =
               parts = Model.init(self(), provider: {Provider, url: "x"}, system: "Be brief.")

      assert Map.keys(parts) == [:tools]
    end

    test "is what the default loop requires, which brings no tool itself" do
      assert %{private: _private, required_tools: ["model"]} =
               parts = DefaultLoop.init(self(), model_params: %{})

      refute is_map_key(parts, :tools)
    end

    test "the default loop refuses options of the wrong type" do
      assert_raise ArgumentError, ":model_params has to be a map", fn ->
        DefaultLoop.init(self(), model_params: [])
      end

      assert_raise ArgumentError, ":max_repeats has to be a non-negative integer", fn ->
        DefaultLoop.init(self(), max_repeats: "3")
      end
    end
  end

  defp run(opts, entries \\ [Entry.input_received("m1", "hi")]) do
    session = Fold.apply_entries(Fold.new([DefaultLoop]), [DefaultLoop], entries)

    tools = %{
      "search" => %{
        description: "Searches.",
        input_schema: %{type: "object"},
        output_schema: %{type: "array"}
      },
      "read" => %{description: nil, input_schema: %{type: "object"}, output_schema: %{}}
    }

    test = self()

    context = %Tool.Context{
      session_id: "s_1",
      line: "main",
      call_id: {"main", 2},
      thread: self(),
      session: %{session | tools: tools},
      emit: fn output ->
        send(test, {:emitted, output})
        :ok
      end
    }

    Model.tool(opts).run.(%{model: "large"}, context)
  end
end
