defmodule Shifu.Plugins.Model do
  @moduledoc """
  A plugin that brings the tool that asks a model, named `"model"`, which
  `Shifu.Plugins.DefaultLoop` calls:

      plugins: [
        MyApp.Tools,
        {Shifu.Plugins.Model, provider: {Shifu.Plugins.Model.OpenAI, base_url: url}, system: "..."},
        {Shifu.Plugins.DefaultLoop, model_params: %{model: "qwen3"}}
      ]

  The arguments of the call are the name of the model and its settings. The
  conversation is in `assigns.messages` of the Session as of the request.

  The model may ask for every tool that isn't internal, whichever plugin brings it.
  They are in the `tools` of the Session.

  ## Options

    * `:provider` - the service, as a module with the `Shifu.Plugins.Model.Provider`
      behaviour or as `{module, opts}`. Required.
    * `:system` - instructions that come before the conversation. It can also be a
      function of the Session as of the request.
    * `:request_timeout` - how many milliseconds a request may take in all, each time
      it is sent. `:infinity` by default, because the provider notices when a service
      says nothing. `:timeout` is the kernel's option for the callbacks of the plugin,
      see `Shifu.Plugin`.
    * `:max_retries` - how often a request that failed is sent again. 3 by default. One
      that the provider says is no use is not sent again, see `t:Shifu.Tool.failure/0`.
    * `:retry_delay` - how many milliseconds to wait after a failed request before it is
      sent again. It doubles with every further failure. 2,000 by default, so 2, 4 and 8
      seconds. With 0 it waits only if the service says so.
    * `:max_retry_delay` - the longest wait in milliseconds. 60,000 by default. It doesn't
      shorten a `:retry_delay` that is longer. If the service says to wait longer than
      this, the request is not sent again.

  An option that is wrong makes `c:Shifu.Plugin.init/2` crash, so the Session
  doesn't start: `Shifu.start_session/1` returns `{:error, %Shifu.PluginCrash{}}`.

  These options are written to the Tape with the list of plugins, and have to be
  storable, see `Shifu.start_session/1`. So a key is given as a reference or a named
  function, never written out.

  ## Secrets and variables

  The `:api_key` of a provider and a value in its `:headers` may be a reference, see
  `Shifu.Plugins.Secrets.secret/1`, `Shifu.Plugins.Secrets.variable/1` and `Shifu.Plugins.Secrets`:

      {Shifu.Plugins.Model,
       provider:
         {Shifu.Plugins.Model.OpenAI,
          base_url: "https://api.deepseek.com/v1",
          api_key: Shifu.Plugins.Secrets.secret("deepseek"),
          headers: [{"x-org", Shifu.Plugins.Secrets.variable("org")}]}}

  A header value is sent as it is. So the secret behind
  `{"authorization", Shifu.Plugins.Secrets.secret("x")}` has to include `"Bearer "`. Then only the whole
  value is taken out of what is written, not the token alone, should a service repeat
  it in an error. So use `:api_key` where you can.

  The `:model_params` of the loop may hold references too, at any depth of maps and
  lists. The Tape keeps the reference.

  The values are read for each request, by calls that are on the Tape, and the
  provider gets them as functions. Its `c:Shifu.Plugins.Model.Provider.init/1` runs when the
  Session starts, without the references, and again for each request if its options
  have some.

  What a source doesn't have is no use to ask for again, so the answer of the call is
  `{:no_retry, reason}`, as it is for a name nobody gave, a read a plugin denied or
  holds, and a Session without `Shifu.Plugins.Secrets`. A source that can't be reached is
  tried again like any failure. What is declared `optional` and not there is left out: the
  key, the header or the parameter.

  ## Streaming

  Subscribers get the answer in pieces, as `{:output, call_id, output}` notices
  with a `t:Shifu.Plugins.Model.Provider.output/0`. After the notice `{:retrying, call_id, reason}`
  the request is sent again, and the pieces from before that don't count any more.

  ## Failures and stops

  A request that fails is sent again after a while, see the options. However often that is,
  it is one call with one outcome on the Tape, and nobody but the subscribers hears of the
  failures before. So a plugin that counts calls, for what they cost, counts one. The provider
  says when it is no use to try again, such as with a wrong key, and how long to wait if the
  service asks for that. Once the last try has failed, `Shifu.Plugins.DefaultLoop` waits for
  the application.

  A request that is cut off, because its line has crashed or the Session is started again, is
  sent again at once, under the same call ID. That is no failure. It may cost twice.

  A stop ends a request at once and closes the connection. An answer that was
  complete before that is written and stays in the conversation, but the tools it
  asks for don't start.

  ## Plugins that change an answer

  Some providers keep what the service sent next to the answer, to send it back, see
  `Shifu.Plugins.Model.Native`. If a plugin changes the text, the tools or the reasoning of
  such an answer, this one takes all of that out. So what a plugin removes is neither
  written nor sent back, whatever the plugin knows about the service. It costs the
  model what it thought for that answer, also if just the name of a tool changes.

  `:reasoning` stays, and may say the same as the text. With `Shifu.Plugins.Model.OpenAI` it
  is in `:extra`, and sent back. A plugin that removes secrets has to look there, too.

  That is done when entries are revised. A plugin that stands before this one gets
  its turn after that. If it changes an answer in `c:Shifu.Plugin.revise_entry/2`
  that it left alone in `c:Shifu.Plugin.prepare_entry/2`, it is too late, and the answer
  is denied with `{:changed_after, plugin}`. Configure this plugin first then.
  """

  use Shifu.Plugin, on_crash: :fail_run

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model.Conversation
  alias Shifu.Plugins.Model.Native
  alias Shifu.Plugins.Model.References
  alias Shifu.Tool

  @schema NimbleOptions.new!(
            provider: [
              required: true,
              type: {:custom, __MODULE__, :provider, []},
              redact: true
            ],
            system: [
              type: {:or, [nil, :string, {:fun, 1}]},
              default: nil,
              redact: true
            ],
            request_timeout: [
              type: {:or, [:pos_integer, {:in, [:infinity]}]},
              default: :infinity,
              redact: true
            ],
            max_retries: [type: :non_neg_integer, default: 3, redact: true],
            retry_delay: [type: :non_neg_integer, default: 2_000, redact: true],
            max_retry_delay: [type: :non_neg_integer, default: 60_000, redact: true]
          )

  @type option ::
          {:provider, module() | {module(), keyword()}}
          | {:system, String.t() | (Shifu.Session.t() -> String.t() | nil) | nil}
          | {:request_timeout, timeout()}
          | {:max_retries, non_neg_integer()}
          | {:retry_delay, non_neg_integer()}
          | {:max_retry_delay, non_neg_integer()}

  @impl Shifu.Plugin
  def init(_thread, opts) do
    parts = %{tools: [tool(opts)]}

    # Only with references, which need the plugin that reads them.
    case opts[:provider] do
      {_provider, provider_opts} -> requiring(parts, References.reads(provider_opts))
      _provider -> parts
    end
  end

  defp requiring(parts, []), do: parts
  defp requiring(parts, reads), do: Map.put(parts, :required_tools, reads)

  # Another plugin may have taken something out that is in there as well.
  @impl Shifu.Plugin
  def revise_entry(session, %{type: :call_finished} = entry) do
    if changed?(session, entry),
      do: update_in(entry.data.value, &Map.delete(&1, :native)),
      else: entry
  end

  @impl Shifu.Plugin
  def check_entry(%{plugin: me} = session, %{type: :call_finished} = entry),
    do: if(changed?(session, entry), do: {:deny, {:changed_after, me}}, else: :ok)

  defp changed?(session, %{data: %{call_id: call_id, value: value}}),
    do: session.calls[call_id].tool == "model" and not Native.intact?(value)

  @doc """
  Builds the tool, named `"model"`, that the plugin brings. An application that
  wraps it brings it with a plugin of its own, which should pass `revise_entry/2` and
  `check_entry/2` on to this one.

  It raises an `ArgumentError` if an option is wrong.
  """
  @spec tool([option()]) :: Tool.t()
  def tool(opts) do
    opts = check(opts)

    {provider, provider_opts} =
      with module when is_atom(module) <- opts.provider, do: {module, []}

    # This checks the options when the Session starts. With references, the provider
    # gets them again for each request, then with the values.
    config = provider.init(References.without(provider_opts))

    %Tool{
      name: "model",
      description: "Asks the model for its next answer.",
      # The parameters are up to the service, and may have atoms as keys.
      input_schema: %{},
      output_schema: DefaultLoop.answer_schema(),
      run: fn params, context ->
        with {:ok, params} <- References.params(params, context),
             {:ok, config} <- config(provider, provider_opts, config, context) do
          provider.request(request(params, context.session, opts.system), context.emit, config)
        end
      end,
      timeout: opts.request_timeout,
      max_retries: opts.max_retries,
      retry_delay: opts.retry_delay,
      max_retry_delay: opts.max_retry_delay,
      # It changes nothing.
      resend: true,
      internal: true
    }
  end

  defp config(provider, provider_opts, config, context) do
    case References.options(provider_opts, context) do
      :none -> {:ok, config}
      {:ok, resolved} -> {:ok, provider.init(resolved)}
      error -> error
    end
  end

  # Only names go into the message. The values may be secret.
  defp check(opts) do
    case NimbleOptions.validate(opts, @schema) do
      {:ok, opts} -> Map.new(opts)
      {:error, error} -> raise ArgumentError, Exception.message(error)
    end
  end

  @doc false
  @spec provider(term()) :: {:ok, module() | {module(), keyword()}} | {:error, String.t()}
  def provider(module) when is_atom(module) and not is_nil(module), do: {:ok, module}

  def provider({module, opts})
      when is_atom(module) and not is_nil(module) and is_list(opts),
      do: {:ok, {module, opts}}

  def provider(_provider), do: {:error, "expected a module or {module, options}"}

  defp request(params, session, system) do
    %{
      params: params,
      system: if(is_function(system, 1), do: system.(session), else: system),
      tools: tools(session.tools),
      messages: Conversation.messages(Map.get(session.assigns, :messages, []))
    }
  end

  # Always in the same order, so that a service can reuse what it computed.
  defp tools(tools) do
    for {name, tool} <- Enum.sort_by(tools, &elem(&1, 0)), do: Map.put(tool, :name, name)
  end
end
