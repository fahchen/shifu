defmodule Shifu.Model do
  @moduledoc """
  The executor that asks a model.

  `Shifu.DefaultLoop` brings it along as `"model"` if its `:model` option is
  set:

      {Shifu.DefaultLoop,
       request: %{model: "qwen3"},
       model: [
         provider: {MyApp.Provider, url: "http://localhost:8000"},
         system: "You review Elixir code.",
         tools: [
           %{
             name: "search",
             description: "Searches the code.",
             parameters: %{
               type: "object",
               properties: %{query: %{type: "string"}},
               required: ["query"]
             }
           }
         ]
       ]}

  The arguments of the call are the name of the model and its settings. The
  conversation is in `assigns.messages` of the Session as of the request, so a
  request that runs again after a crash asks the same thing.

  ## Options

    * `:provider` - the service, as a module with the `Shifu.Model.Provider`
      behaviour or as `{module, opts}`. Required.
    * `:system` - instructions that come before the conversation
    * `:tools` - what the model may ask for, see `t:Shifu.Model.Provider.tool/0`.
      Each needs an executor of the same name. The model gives the arguments as
      a map with strings as keys.

  `:system` and `:tools` can also be a function of the Session as of the request,
  for instance to offer the tools that a plugin put into `assigns`. It should
  depend on nothing else, or a request that runs again asks something new.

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

  @behaviour Shifu.Executor

  alias Shifu.Model.Conversation
  alias Shifu.Model.Provider

  @options [:provider, :system, :tools]

  @type output :: :started | Provider.output()

  @impl Shifu.Executor
  def run(params, context) do
    with {:ok, {provider, provider_opts}} <- provider(context.opts) do
      context.emit.(:started)

      request = %{
        params: params,
        system: option(context, :system, nil),
        tools: option(context, :tools, []),
        turns: Conversation.turns(context.session.assigns.messages)
      }

      provider.request(request, context.emit, provider_opts)
    end
  end

  @impl Shifu.Executor
  def recover(_params, _ref, _context), do: :retry

  @impl Shifu.Executor
  def drop_on_stop?, do: true

  # Only names go into the errors. The values may be secret, and errors are
  # written to the Tape.
  defp provider(opts) do
    case {Keyword.keys(opts) -- @options, opts[:provider]} do
      {[], nil} -> {:error, {:missing_option, :provider}}
      {[], {module, opts}} -> {:ok, {module, opts}}
      {[], module} -> {:ok, {module, []}}
      {unknown, _provider} -> {:error, {:unknown_options, unknown}}
    end
  end

  defp option(context, name, default) do
    case Keyword.get(context.opts, name, default) do
      fun when is_function(fun, 1) -> fun.(context.session)
      value -> value
    end
  end
end
