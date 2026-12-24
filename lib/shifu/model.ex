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
  conversation is in `assigns.messages` of the Session as of the request, so a
  request that runs again after a crash asks the same thing.

  The model may ask for every tool that has a schema, whichever plugin brings it.
  They are in the `tools` of the Session.

  ## Options

    * `:provider` - the service, as a module with the `Shifu.Model.Provider`
      behaviour or as `{module, opts}`. Required.
    * `:system` - instructions that come before the conversation. It can also be a
      function of the Session as of the request. It should depend on nothing
      else, or a request that runs again asks something new.
    * `:timeout` - how many milliseconds a request may take in all. `:infinity` by
      default, because the provider notices when a service says nothing.

  None of these options is written to the Tape or to a snapshot.

  ## Streaming

  Subscribers get the answer in pieces, as `{:output, call_id, output}` notices
  with a `t:output/0`. It starts over with `:started` if the request runs again.

  ## Crashes and stops

  Asking a model changes nothing, so a request that got lost is sent again. It
  may cost twice.

  A stop ends a request at once and closes the connection. The answer is
  dropped, even if it has just arrived.
  """

  alias Shifu.Model.Conversation
  alias Shifu.Model.Provider
  alias Shifu.Tool

  @defaults [provider: nil, system: nil, timeout: :infinity]

  @type output :: :started | Provider.output()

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
      run: fn params, context ->
        context.emit.(:started)
        provider.request(request(params, context.session, opts.system), context.emit, config)
      end,
      recover: :retry,
      drop_on_stop: true,
      timeout: opts.timeout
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
