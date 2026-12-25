defmodule Shifu.Model do
  @moduledoc """
  The tool that asks a model.

  `Shifu.DefaultLoop` brings it along if its `:model` option is set:

      plugins: [
        MyApp.Files,
        {Shifu.DefaultLoop,
         request: %{model: "qwen3"},
         model: [
           provider: {Shifu.Model.OpenAI, base_url: "http://localhost:11434/v1"},
           system: "You review Elixir code."
         ]}
      ]

  The arguments of the call are the name of the model and its settings. The
  conversation is in `assigns.messages` of the Session as of the request.

  The model may ask for every tool that isn't internal, whichever plugin brings it.
  They are in the `tools` of the Session.

  ## Options

    * `:provider` - the service, as a module with the `Shifu.Model.Provider`
      behaviour or as `{module, opts}`. Required.
    * `:system` - instructions that come before the conversation. It can also be a
      function of the Session as of the request.
    * `:timeout` - how many milliseconds a request may take in all. `:infinity` by
      default, because the provider notices when a service says nothing.

  None of these options is written to the Tape or to a snapshot.

  ## Streaming

  Subscribers get the answer in pieces, as `{:output, call_id, output}` notices
  with a `t:Shifu.Model.Provider.output/0`. The pieces of a request that failed
  are not part of the conversation. The next one has a call ID of its own.

  ## Failures and stops

  A request is sent once. If it fails, breaks or gets lost with its node, the
  loop sends a new one, see the options of `Shifu.DefaultLoop`. It may cost twice.

  A stop ends a request at once and closes the connection. An answer that was
  complete before that is written and stays in the conversation, but the tools it
  asks for don't start.
  """

  alias Shifu.DefaultLoop
  alias Shifu.Model.Conversation
  alias Shifu.Tool

  @defaults [provider: nil, system: nil, timeout: :infinity]

  @type option ::
          {:provider, module() | {module(), keyword()}}
          | {:system, String.t() | (Shifu.Session.t() -> String.t() | nil) | nil}
          | {:timeout, timeout()}

  @doc """
  Builds the tool, named `"model"`.

  It raises if an option is wrong, so that the Session doesn't start.
  """
  @spec tool([option()]) :: Tool.t()
  def tool(opts) do
    opts = check(opts)

    {provider, provider_opts} =
      with module when is_atom(module) <- opts.provider, do: {module, []}

    config = provider.init(provider_opts)

    %Tool{
      name: "model",
      description: "Asks the model for its next answer.",
      # The parameters are up to the service, and may have atoms as keys.
      input_schema: %{},
      output_schema: DefaultLoop.answer_schema(),
      run: fn params, context ->
        provider.request(request(params, context.session, opts.system), context.emit, config)
      end,
      timeout: opts.timeout,
      internal: true
    }
  end

  # Only names go into the message. The values may be secret.
  defp check(opts) do
    unknown = Keyword.keys(opts) -- Keyword.keys(@defaults)

    if unknown != [],
      do: raise(ArgumentError, "unknown options for the model: #{inspect(unknown)}")

    if opts[:provider] == nil, do: raise(ArgumentError, "the model needs a :provider")
    @defaults |> Keyword.merge(opts) |> Map.new()
  end

  defp request(params, session, system) do
    %{
      params: params,
      system: if(is_function(system, 1), do: system.(session), else: system),
      tools: tools(session.tools),
      turns: Conversation.turns(Map.get(session.assigns, :messages, []))
    }
  end

  # Always in the same order, so that a service can reuse what it computed.
  defp tools(tools) do
    for {name, tool} <- Enum.sort_by(tools, &elem(&1, 0)), do: Map.put(tool, :name, name)
  end
end
