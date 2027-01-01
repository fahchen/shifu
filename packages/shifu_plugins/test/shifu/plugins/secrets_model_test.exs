defmodule Shifu.Plugins.SecretsModelTest do
  # References in the options of the model and in the parameters of its requests,
  # with a service that is made up.
  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.FakeService
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model
  alias Shifu.Plugins.Model.Anthropic
  alias Shifu.Plugins.Model.OpenAI
  alias Shifu.Plugins.Secrets
  alias Shifu.Tape

  @moduletag :tmp_dir

  @key "made-up-model-key-7a1d"
  @url "http://service.test/v1"
  @events {:response, 200, [{"content-type", "text/event-stream"}]}

  setup context do
    storage =
      {Shifu.FaultyTape, adapter: Shifu.Tape.Jsonl, dir: context.tmp_dir, faults: context.faults}

    %{storage: storage, tape: Tape.new(context.id, storage)}
  end

  # A source that says what the Agent behind the key holds.
  defmodule Vault do
    @behaviour Shifu.Plugins.Secrets.Source

    @impl Shifu.Plugins.Secrets.Source
    def fetch(session), do: Elixir.Agent.get(session, & &1)
  end

  defmodule Guard do
    use Shifu.Scripted, only: [:check_entry]
  end

  defmodule Own do
    @behaviour Shifu.Plugins.Model.Provider

    @impl Shifu.Plugins.Model.Provider
    def init(opts) do
      send(Shifu.Held.pid(opts[:test]), {:init, opts})
      opts
    end

    @impl Shifu.Plugins.Model.Provider
    def request(_request, _emit, opts) do
      send(Shifu.Held.pid(opts[:test]), {:key, opts[:api_key] && opts[:api_key].()})
      {:ok, %{text: "hi", tools: []}}
    end
  end

  # A provider that is named without options.
  defmodule Bare do
    @behaviour Shifu.Plugins.Model.Provider

    @impl Shifu.Plugins.Model.Provider
    def init([]), do: []

    @impl Shifu.Plugins.Model.Provider
    def request(_request, _emit, []), do: {:ok, %{text: "hi", tools: []}}
  end

  defp vault(answer) do
    start_supervised!({Elixir.Agent, fn -> answer end}, id: make_ref())
  end

  defp change(vault, answer), do: Elixir.Agent.update(vault, fn _old -> answer end)

  defp says(text) do
    chunk = %{choices: [%{index: 0, delta: %{content: text}, finish_reason: "stop"}]}
    [@events, {:send, "data: #{JSON.encode!(chunk)}\n\ndata: [DONE]\n\n"}]
  end

  defp model(service, opts, provider \\ OpenAI) do
    provider_opts = [base_url: @url, req_options: service] ++ opts
    {Model, retry_delay: 0, provider: {provider, provider_opts}}
  end

  defp session(context, plugins) do
    session = start(context, plugins: plugins)
    :ok = Shifu.subscribe(session)
    session
  end

  # One call of the model, without a loop.
  defp ask(session, params \\ %{model: "m"}, id \\ "c1") do
    :ok = push_and_wait(session, {:call, "model", params}, id: id)

    assert_receive {:shifu, _id, {:entry, %{type: :call_requested, data: %{tool: "model"}} = e}}

    call = Entry.position(e)

    assert_receive {:shifu, _id,
                    {:entry, %{type: :call_finished, data: %{call_id: ^call} = data}}},
                   500

    data
  end

  # Without the lists of plugins, see `entries/1`.
  defp on_tape(context) do
    {:ok, %{"main" => entries}} = Tape.read(context.tape)
    Enum.reject(entries, &(&1.type == :plugins_changed))
  end

  defp refute_on_tape(context, value) do
    [file] = Path.wildcard(Path.join(context.tmp_dir, "*/*.jsonl"))
    refute File.read!(file) =~ value
    refute inspect(on_tape(context), limit: :infinity, printable_limit: :infinity) =~ value
  end

  for {provider, header, sent} <- [
        {OpenAI, "authorization", "Bearer #{@key}"},
        {OpenAI.Responses, "authorization", "Bearer #{@key}"},
        {Anthropic, "x-api-key", @key}
      ] do
    test "#{inspect(provider)} sends the key behind a reference, which is not on the Tape",
         context do
      service = FakeService.start([[{:response, 401, []}, {:send, "no"}]])
      secrets = {Secrets, secrets: %{"key" => {Vault, vault({:ok, @key})}}}
      opts = [api_key: Secrets.secret("key")]
      session = session(context, [secrets, model(service, opts, unquote(provider))])

      assert %{outcome: :error} = ask(session)
      assert_receive {:request, 1, %{headers: headers}}
      assert headers[unquote(header)] == [unquote(sent)]

      assert %{data: %{source: {:call, {"main", 3}}, args: %{name: "key"}}} =
               Enum.find(on_tape(context), &match?(%{data: %{tool: "read_secret"}}, &1))

      refute_on_tape(context, @key)
    end
  end

  test "sends headers behind references, and all others as they are", context do
    service = FakeService.start([says("hi")])
    token = "Bearer #{@key}"

    secrets =
      {Secrets,
       secrets: %{"token" => {Vault, vault({:ok, token})}}, variables: %{"org" => "acme"}}

    headers = [
      {"authorization", Secrets.secret("token")},
      {"x-org", Secrets.variable("org")},
      {"x-plain", "yes"}
    ]

    session = session(context, [secrets, model(service, headers: headers)])

    assert %{outcome: :ok} = ask(session)
    assert_receive {:request, 1, %{headers: sent}}
    assert %{"authorization" => [^token], "x-org" => ["acme"], "x-plain" => ["yes"]} = sent
    refute_on_tape(context, @key)
  end

  test "resolves references in the parameters for each request, and the Tape keeps them",
       context do
    service = FakeService.start([says("one"), says("two")])
    name = vault({:ok, "small"})
    secrets = {Secrets, variables: %{"model" => {Vault, name}, "stop" => "END"}}
    session = session(context, [secrets, model(service, [])])

    params = %{
      model: Secrets.variable("model"),
      stop: [Secrets.variable("stop"), "x"],
      extra: %{deep: [%{model: Secrets.variable("model")}]},
      at: ~D[2026-01-01]
    }

    assert %{outcome: :ok} = ask(session, params)
    assert_receive {:request, 1, %{body: body}}

    assert %{
             "model" => "small",
             "stop" => ["END", "x"],
             "extra" => %{"deep" => [%{"model" => "small"}]},
             "at" => "2026-01-01"
           } = JSON.decode!(body)

    change(name, {:ok, "large"})
    assert %{outcome: :ok} = ask(session, params, "c2")
    assert_receive {:request, 2, %{body: body}}
    assert %{"model" => "large"} = JSON.decode!(body)

    assert [%{data: %{args: ^params}} | _later] =
             Enum.filter(on_tape(context), &match?(%{data: %{tool: "model"}}, &1))
  end

  test "goes without what is optional and not there", context do
    service = FakeService.start([says("hi")])
    gone = vault({:error, :not_found})

    secrets =
      {Secrets,
       secrets: %{"key" => {Vault, gone, optional: true}},
       variables: %{"seed" => {Vault, gone, optional: true}}}

    opts = [api_key: Secrets.secret("key"), headers: [{"x-key", Secrets.secret("key")}]]
    session = session(context, [secrets, model(service, opts)])

    seed = Secrets.variable("seed")
    assert %{outcome: :ok} = ask(session, %{model: "m", seed: seed, stop: [seed, "x"]})
    assert_receive {:request, 1, %{headers: headers, body: body}}
    refute Map.has_key?(headers, "authorization")
    refute Map.has_key?(headers, "x-key")
    assert %{"stop" => ["x"]} = body = JSON.decode!(body)
    refute Map.has_key?(body, "seed")

    # The read itself still says that there was none.
    assert Enum.any?(on_tape(context), &match?(%{data: %{value: :not_found}}, &1))
  end

  # The Run of a loop, up to what it says when it gives up or has an answer.
  defp run(context, plugins) do
    loop = {DefaultLoop, model_params: %{model: "m"}}
    session = session(context, Enum.concat(plugins, [loop]))
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:shifu, _id, {:entry, %{type: :run_finished}}}, 500

    for %{data: %{tool: "model"}} = entry <- on_tape(context),
        do: outcome(context, Entry.position(entry))
  end

  defp outcome(context, call) do
    Enum.find_value(on_tape(context), fn
      %{type: :call_finished, data: %{call_id: ^call} = data} -> data
      _other -> nil
    end)
  end

  test "asks once if there is no key", context do
    key = vault({:ok, @key})
    secrets = {Secrets, secrets: %{"key" => {Vault, key}}}
    service = FakeService.start([])
    model = model(service, api_key: Secrets.secret("key"))
    session = session(context, [secrets, model, DefaultLoop])
    change(key, {:error, :not_found})

    :ok = send_and_wait(session, "m1", "hi")

    assert_receive {:shifu, _id,
                    {:entry, %{type: :call_finished, data: %{value: {:no_retry, _reason}}}}}

    # All that the loop does about it is done.
    _state = rest(context)

    assert [%{outcome: :error, value: {:no_retry, {:secret_not_found, "key"}}}] =
             for(
               %{data: %{tool: "model"}} = entry <- on_tape(context),
               do: outcome(context, Entry.position(entry))
             )
  end

  test "asks again while the source of the key can't be reached", context do
    test = self()
    key = vault({:error, :unavailable})
    service = FakeService.start([says("hi")])

    # The source is back once the first read has failed.
    back = fn _session, entry ->
      with %{type: :call_finished, data: %{outcome: :error}} <- entry do
        send(test, :failed)
        change(key, {:ok, @key})
      end

      :ok
    end

    plugins = [
      {Secrets, secrets: %{"key" => {Vault, key}}},
      {Guard, check_entry: back},
      model(service, api_key: Secrets.secret("key"))
    ]

    assert [%{outcome: :ok}] = run(context, plugins)
    assert_received :failed
    unavailable = {:secret_unavailable, "key"}
    assert_received {:shifu, _id, {:notice, {:retrying, _call_id, ^unavailable}}}
  end

  test "has the reason of a plugin that denies or holds the read", context do
    for {answer, what} <- [{{:deny, "no"}, :rejected}, {{:hold, "later"}, :held}] do
      check = fn
        _session, %{type: :call_requested, data: %{tool: "read_secret"}} -> answer
        _session, _entry -> :ok
      end

      context = %{context | id: "#{context.id} #{what}"}

      plugins = [
        {Secrets, secrets: %{"key" => {Vault, vault({:ok, @key})}}},
        {Guard, check_entry: check},
        model(FakeService.start([]), api_key: Secrets.secret("key"))
      ]

      session = session(context, plugins)
      assert %{outcome: :error, value: {:no_retry, {^what, _why}}} = ask(session)
    end
  end

  test "says that a name nobody gave is no use", context do
    session =
      session(context, [
        {Secrets, []},
        model(FakeService.start([]), api_key: Secrets.secret("kye"))
      ])

    assert %{value: {:no_retry, {:unknown_secret, "kye"}}} = ask(session)
  end

  test "says that parameters need Shifu.Plugins.Secrets", context do
    session = session(context, [model(FakeService.start([]), [])])
    params = %{model: Secrets.variable("model")}
    assert %{outcome: :error, value: {:no_retry, :not_configured}} = ask(session, params)
  end

  test "doesn't start without Shifu.Plugins.Secrets if its options have references", context do
    plugins = [model(FakeService.start([]), api_key: Secrets.secret("key"))]

    assert {:error, {:missing_tool, "read_secret", _who}} =
             Shifu.start_session(
               id: context.id,
               tape: context.storage,
               plugins: Shifu.Held.name(plugins)
             )
  end

  test "refuses a key that is written into the headers, without saying it", context do
    for name <- ~w(authorization X-API-Key api-key x-goog-api-key Proxy-Authorization cookie),
        provider <- [OpenAI, OpenAI.Responses, Anthropic] do
      # Beside a reference as well
      headers = [{name, @key}, {"x-org", Secrets.variable("org")}]
      plugins = [{Secrets, []}, model(FakeService.start([]), [headers: headers], provider)]

      assert {:error, reason} =
               Shifu.start_session(
                 id: context.id,
                 tape: context.storage,
                 plugins: Shifu.Held.name(plugins)
               )

      assert %Shifu.PluginCrash{reason: %ArgumentError{message: text}} = reason
      assert text =~ inspect(name)
      refute inspect(reason, limit: :infinity, printable_limit: :infinity) =~ @key
    end
  end

  test "gives a provider of its own the key as a function", context do
    secrets = {Secrets, secrets: %{"key" => {Vault, vault({:ok, @key})}}}
    own = {Model, retry_delay: 0, provider: {Own, test: self(), api_key: Secrets.secret("key")}}
    session = session(context, [secrets, own])

    # At the start there is no value yet.
    assert_receive {:init, opts}
    assert opts[:api_key].() == nil
    assert %{outcome: :ok} = ask(session)
    assert_receive {:key, @key}
  end

  test "needs nothing for a provider without references", context do
    thread = Shifu.thread(context.id)
    parts = Model.init(thread, provider: {Own, test: Shifu.Held.name(self())})
    refute Map.has_key?(parts, :required_tools)
    assert %{tools: [_model]} = Model.init(thread, provider: Bare)
  end

  test "has the key taken out of an answer, which Shifu.Plugins.Model doesn't take for a change",
       context do
    events = [
      {"message_start", %{message: %{usage: %{input_tokens: 1}}}},
      {"content_block_start", %{index: 0, content_block: %{type: "text", text: ""}}},
      {"content_block_delta", %{index: 0, delta: %{type: "text_delta", text: "it is #{@key}"}}},
      {"content_block_stop", %{index: 0}},
      {"message_delta", %{delta: %{stop_reason: "end_turn"}, usage: %{output_tokens: 1}}},
      {"message_stop", %{}}
    ]

    stream =
      for {type, data} <- events,
          do: "event: #{type}\ndata: #{JSON.encode!(Map.put(data, :type, type))}\n\n"

    service = FakeService.start([[@events, {:send, stream}]])
    secrets = {Secrets, secrets: %{"key" => {Vault, vault({:ok, @key})}}}

    session =
      session(context, [secrets, model(service, [api_key: Secrets.secret("key")], Anthropic)])

    assert %{outcome: :ok, value: %{text: "it is [secret:key]"} = answer} = ask(session)
    refute Map.has_key?(answer, :native)
    refute_on_tape(context, @key)
  end
end
