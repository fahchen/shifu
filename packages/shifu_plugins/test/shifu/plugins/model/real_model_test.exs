defmodule Shifu.RealModelTest do
  # The model tool, the default loop and the kernel together, with a real
  # service. It costs money there, so it only runs when it is asked for:
  #
  #     SHIFU_MODEL_BASE_URL=... SHIFU_MODEL=... mix test --only real_model
  #
  # SHIFU_MODEL_PROTOCOL says which API to use, by default chat completions.
  # See "Test against a real model" in the README.
  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model.Anthropic
  alias Shifu.Plugins.Model.OpenAI

  # The provider, and what the limit of an answer is called there.
  @providers %{
    "chat_completions" => {OpenAI, :max_tokens},
    "responses" => {OpenAI.Responses, :max_output_tokens},
    "anthropic" => {Anthropic, :max_tokens}
  }

  @protocol System.get_env("SHIFU_MODEL_PROTOCOL", "chat_completions")
  @base_url System.get_env("SHIFU_MODEL_BASE_URL", "")
  @model System.get_env("SHIFU_MODEL", "")

  @moduletag :real_model
  # A model on a small machine takes its time.
  @moduletag timeout: 600_000

  if @base_url == "" or @model == "" do
    @moduletag skip: "set SHIFU_MODEL_BASE_URL and SHIFU_MODEL"
  end

  # Services without a key, such as Ollama, need none. A capture of this function
  # can be an option, and the key itself never is.
  def key, do: System.get_env("SHIFU_MODEL_API_KEY")

  test "gets a plain reply", context do
    {:finished, run} = ask(context, "Reply with the single word: pong")

    # A small model may not keep to the word, so any text counts.
    assert run.text =~ ~r/\S/
    assert run.tools == []
  end

  test "streams the reply in pieces that add up to it", context do
    {:finished, run} = ask(context, "Count from 1 to 20, separated by spaces.")

    assert [_first, _second | _more] = run.pieces
    assert Enum.join(run.pieces) == run.text
  end

  test "runs the tool the model asks for and tells it the result", context do
    # The model can only know it from the tool.
    code = Integer.to_string(System.unique_integer([:positive]) + 731_000)

    lookup_code = [
      description: "Returns the access code of a room.",
      input_schema: %{type: "object", properties: %{room: %{type: "string"}}, required: ["room"]},
      run: fn _args, _context -> {:ok, %{code: code}} end
    ]

    {:finished, run} =
      ask(
        context,
        "Call the lookup_code tool for the room \"blue\", then tell me the code it returned.",
        toolbox: %{"lookup_code" => lookup_code}
      )

    assert "lookup_code" in run.tools
    assert run.text =~ code
  end

  test "runs a tool without arguments and goes on with the conversation", context do
    code = Integer.to_string(System.unique_integer([:positive]) + 731_000)
    test = self()

    read_code = [
      description: "Returns the access code. Takes no arguments.",
      input_schema: %{type: "object", properties: %{}},
      run: fn args, _context ->
        send(test, {:read_code, args})
        {:ok, %{code: code}}
      end
    ]

    session = open(context, toolbox: %{"read_code" => read_code})

    {:finished, first} =
      say(session, "m1", "Call the read_code tool, then tell me the code it returned.")

    assert_received {:read_code, args} when args == %{}
    assert "read_code" in first.tools
    assert first.text =~ code

    # The service gets back all it said before, its own reasoning included, and may
    # refuse what isn't as it was.
    {:finished, second} =
      say(session, "m2", "Without calling a tool: which code did you just tell me?")

    assert second.tools == []
    assert second.text =~ code
  end

  test "reports the error response of the service", context do
    {_provider, limit} = provider()

    # Services differ in what they forgive, but not in a limit that is no number. A
    # temperature may be ignored while the model thinks, as DeepSeek does.
    assert {:failed, reason} = ask(context, "hi", model_params: %{limit => "many"})

    # Most say that the request is wrong, which is then not sent again.
    error = with {:no_retry, error} <- reason, do: error
    assert {:http_status, status, _error} = error
    assert status in 400..599
  end

  # Sends one input to a Session of its own.
  defp ask(context, input, opts \\ []), do: context |> open(opts) |> say("m1", input)

  defp open(context, opts) do
    {model_params, opts} = Keyword.pop(opts, :model_params, %{})
    {provider, _limit} = provider()
    api_key = if key() not in [nil, ""], do: &__MODULE__.key/0

    provider = {provider, base_url: @base_url, api_key: api_key}

    plugins = [
      {Shifu.Plugins.Model, provider: provider, max_retries: 0},
      {DefaultLoop, model_params: Map.put(model_params, :model, @model)}
    ]

    session = start(context, [plugins: plugins] ++ opts)
    :ok = Shifu.subscribe(session)
    session
  end

  # Follows the Runs until the model has answered without asking for a tool, or a request fails.
  defp say(session, id, input) do
    :ok = send_and_wait(session, id, input)
    follow(%{text: nil, more?: true, pieces: [], tools: [], requests: []})
  end

  defp provider do
    case @providers do
      %{@protocol => provider} ->
        provider

      protocols ->
        flunk("SHIFU_MODEL_PROTOCOL has to be one of #{Enum.join(Map.keys(protocols), ", ")}")
    end
  end

  defp follow(run) do
    receive do
      {:shifu, _id, {:notice, {:output, _call, {:text, piece}}}} ->
        follow(%{run | pieces: [piece | run.pieces]})

      {:shifu, _id, {:entry, %{type: :call_requested, data: %{tool: "model"}} = entry}} ->
        # Only the pieces of the last answer count.
        follow(%{run | pieces: [], requests: [Entry.position(entry) | run.requests]})

      {:shifu, _id, {:entry, %{type: :call_requested, data: %{tool: tool}}}} ->
        follow(%{run | tools: [tool | run.tools]})

      {:shifu, _id, {:entry, %{type: :call_finished, data: %{outcome: :ok} = data}}} ->
        # The text is that of the last answer, not the result of a tool.
        if data.call_id in run.requests,
          do: follow(%{run | text: data.value[:text], more?: data.value.tools != []}),
          else: follow(run)

      {:shifu, _id, {:entry, %{type: :call_finished, data: %{value: value}}}} ->
        {:failed, value}

      # What came of a tool, the model is told in the next Run.
      {:shifu, _id, {:entry, %{type: :run_finished}}} when not run.more? ->
        {:finished, %{run | pieces: Enum.reverse(run.pieces)}}

      {:shifu, _id, _other} ->
        follow(run)
    after
      300_000 -> flunk("the Run did not end")
    end
  end
end
