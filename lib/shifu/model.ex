defmodule Shifu.Model do
  @moduledoc """
  A plugin that brings the tool that asks a model, named `"model"`, which
  `Shifu.DefaultLoop` calls:

      plugins: [
        MyApp.Tools,
        {Shifu.Model, provider: {Shifu.Model.OpenAI, base_url: url}, system: "..."},
        {Shifu.DefaultLoop, model_params: %{model: "qwen3"}}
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
    * `:request_timeout` - how many milliseconds a request may take in all.
      `:infinity` by default, because the provider notices when a service says
      nothing. `:timeout` is the kernel's option for the callbacks of the plugin,
      see `Shifu.Plugin`.

  An option that is wrong makes `c:Shifu.Plugin.init/2` crash, so the Session
  doesn't start: `Shifu.start_session/1` returns `{:error, %Shifu.PluginCrash{}}`.

  None of these options is written to the Tape or to a snapshot.

  ## Streaming

  Subscribers get the answer in pieces, as `{:output, call_id, output}` notices
  with a `t:Shifu.Model.Provider.output/0`. The pieces of a request that failed
  are not part of the conversation. The next one has a call ID of its own.

  ## Failures and stops

  A request is sent once. If it fails, breaks or gets lost with its node, the
  loop sends a new one after a while, see the options of `Shifu.DefaultLoop`. It may
  cost twice. The provider says when that is no use, such as with a wrong key, and
  how long to wait if the service asks for that.

  A stop ends a request at once and closes the connection. An answer that was
  complete before that is written and stays in the conversation, but the tools it
  asks for don't start.
  """

  use Shifu.Plugin

  alias Shifu.DefaultLoop
  alias Shifu.Model.Conversation
  alias Shifu.Tool

  @defaults [provider: nil, system: nil, request_timeout: :infinity]

  @type option ::
          {:provider, module() | {module(), keyword()}}
          | {:system, String.t() | (Shifu.Session.t() -> String.t() | nil) | nil}
          | {:request_timeout, timeout()}

  @impl Shifu.Plugin
  def init(_agent, opts), do: %{tools: [tool(opts)]}

  @doc """
  Builds the tool, named `"model"`, that the plugin brings. An application that
  wraps it brings it with a plugin of its own.

  It raises an `ArgumentError` if an option is wrong.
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
      timeout: opts.request_timeout,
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
