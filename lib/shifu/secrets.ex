defmodule Shifu.Secrets do
  @moduledoc """
  A plugin that gives secrets and variables names, and reads them when they are used.

      plugins: [
        {Shifu.Secrets,
         variables: %{"org" => "acme"},
         secrets: %{
           "github" => {MyApp.Vault, "kv/agents/github"},
           "slack" => {:env, "SLACK_TOKEN", optional: true}
         }},
        {MyApp.GitHub, org: Shifu.variable("org"), token: Shifu.secret("github")},
        MyApp.Loop
      ]

  Other plugins are configured with the references, and their tools get the values:

      run: fn %{"title" => title}, context ->
        with {:ok, org} <- Shifu.Secrets.fetch(context, opts[:org]),
             {:ok, token} <- Shifu.Secrets.fetch(context, opts[:token]) do
          GitHub.open_issue(org, title, token)
        end
      end

  It belongs in front, and a line has only one. A plugin that can't do without it
  has `"read_secret"` or `"read_variable"` in its `:required_tools`.

  ## Options

    * `:secrets` - by name, where each comes from
    * `:variables` - the same for what isn't secret. It may be written here as it is,
      and is then stored as it is.

    * `:redact` - `false` to only read, and take nothing out. `true` by default.

  A source is `{:env, "NAME"}`, `{module, key}` for a module with the
  `Shifu.Secrets.Source` behaviour, or a named function such as
  `&MyApp.Tokens.slack/0`. To have the Session start without it, add
  `optional: true` at the end: `{:env, "NAME", optional: true}` or
  `{&MyApp.Tokens.slack/0, optional: true}`. A variable that is a tuple of two with an
  atom first is taken for a `{module, key}`.

  Each source is asked once when the Session starts, all at once, and no value is
  kept. One that has nothing makes the start fail, with the name in the reason.
  One that can't be reached is only logged.

  ## Reads are on the Tape

  A read is a call of the internal tool `read_secret` or `read_variable`, with
  `%{name: name, for: call_id}` as arguments and `message: false`, so it isn't a part
  of the conversation. Plugins are asked about it. The result of a secret is
  `"[secret:name]"`, that of a variable is its value. A secret goes from the source
  to whoever asked for it between processes, and is never in an entry.

  A plugin that is to keep a secret from a tool has to refuse the request of the
  read in `c:Shifu.Plugin.check_entry/2`. When the result comes by, the value has
  been handed over, so refusing that one is too late.

  ## Redaction

  Before an entry is written, the secrets that were read since the line was idle are replaced
  with `[secret:name]`: in inputs, arguments, results, custom entries, values for
  `assigns` and the metadata of every entry. So a tool that puts one into its result
  or its error doesn't bring it onto the Tape, nor does the model, which may repeat it some
  Runs later. What a call in the background read is
  taken out until that call has its outcome. Only the arguments of the reads
  themselves stay.

  When a process that a plugin brings along reads while no Run is open, the read has
  a short Run of its own, and the line is idle after it. So the value isn't taken out of what that process writes later,
  with `Shifu.append/4` for instance.

  A value is also found as `inspect` prints it, as JSON encodes it and as it looks
  in a URL, and it is looked for in the values and keys of maps, in lists, tuples
  and the fields of structs. A secret of less than 8 bytes is taken out as well,
  with a warning: it may hit words that have nothing to do with it.

  A process keeps those values, for nothing but this. If it crashes, they are not
  taken out any more. While it is gone, a line that has asked for a secret
  writes nothing that plugins are asked about until it is idle, and its Run fails if that
  goes on for all tries, as when a plugin breaks. If it crashed too often, it stays gone: close the Session and start
  it again.

  Not found are:

    * a value that is encoded in another way, such as base64, split up or cut off
    * a value in pieces of iodata, or in a charlist
    * a secret that nobody has read since the line was idle, such as one that a tool wrote
      to a file the day before
    * what is not an entry: logs, messages of exceptions in them, what a tool streams
      with `emit`, see `redact/2`, and the list of plugins with its options
    * what a plugin can't change: IDs, names, the reason of an end and the metadata
      of a stop by the application

  A command can encode a value before it prints it. `hidden_env/1` keeps the
  environment variables of secrets from it, which isn't enough against one that may
  read the environment of the node: that takes a sandbox or another user.
  """

  use Shifu.Plugin, on_crash: :fail_run

  require Logger

  alias Shifu.Entry
  alias Shifu.Secrets.Keeper
  alias Shifu.Secrets.Redaction
  alias Shifu.Secrets.Ref
  alias Shifu.Secrets.Scope
  alias Shifu.Secrets.Source
  alias Shifu.Tool
  alias Shifu.Tool.Context

  @options [secrets: :secret, variables: :variable]
  @reads ["read_secret", "read_variable"]
  # In bytes. What is shorter may well be a word of its own.
  @short 8

  @typedoc """
  Why there is no value.

    * `{:secret_not_found, name}`, `{:variable_not_found, name}` - the source has none
    * `{:secret_unavailable, name}`, `{:variable_unavailable, name}` - the source
      can't be reached, or the processes of this plugin are gone
    * `{:unknown_secret, name}`, `{:unknown_variable, name}` - nobody gave that name
    * `:not_configured` - the Session has no `Shifu.Secrets`
    * `{:rejected, reason}`, `{:held, reason}` - a plugin denied the read, or has it
      wait
    * `:cancelled` - the read ended without a value, such as by a stop
    * what else `Shifu.call/4` answers, such as `:stopping`
  """
  @type error :: {atom(), String.t()} | {:rejected, term()} | term()

  @impl Shifu.Plugin
  def init(thread, opts) do
    {redact?, opts} = Keyword.pop(opts, :redact, true)

    if not is_boolean(redact?),
      do: raise(ArgumentError, ":redact has to be true or false")

    named = parse!(opts)
    check!(named, redact?)
    env = for {_name, {{:env, variable}, _optional?}} <- named.secret, do: variable

    %{
      tools: [tool(:secret, named.secret, redact?), tool(:variable, named.variable, redact?)],
      private: %{redact: redact?, reads: %{}},
      # The variables are apart, so a change of the list that only names others leaves
      # the keeper, and what it has, as it is.
      children: [{Keeper, name: keeper(thread), thread: thread}, env_spec(thread, env)]
    }
  end

  @impl Shifu.Plugin
  def prepare_entry(session, entry), do: clean(session, entry)

  # Once more, for what another plugin has put in since.
  @impl Shifu.Plugin
  def revise_entry(session, entry), do: clean(session, entry)

  @impl Shifu.Plugin
  def apply_entry(%{private: %{redact: true, reads: reads}} = session, entry),
    do: put_private(session, :reads, reads_after(reads, session, entry))

  defp reads_after(
         reads,
         session,
         %{type: :call_requested, data: %{tool: "read_secret"}} = entry
       ),
       do: Map.put(reads, Entry.position(entry), Scope.read(session.calls, entry.data.args[:for]))

  defp reads_after(reads, _session, entry), do: Scope.written(reads, entry)

  # The call that asked for a read, if it was one of a call.
  defp holder(%{for: call_id}), do: call_id
  defp holder(_args), do: nil

  # Without a read of a secret nobody is asked.
  defp clean(%{private: %{reads: reads}} = session, entry) when map_size(reads) > 0 do
    keeper = session.id |> Shifu.thread(session.line) |> keeper()

    case kept(keeper, Map.keys(reads)) do
      [] -> entry
      secrets -> %{entry | data: clean_data(entry, secrets)}
    end
  end

  defp clean(_session, entry), do: entry

  defp clean_data(%Entry{data: data} = entry, secrets) do
    contents = Redaction.redact(Map.take(data, contents(entry)), secrets)
    Map.merge(data, contents)
  end

  # What a plugin may change. The reads keep their arguments, or a short secret in a
  # name would keep its value from being read.
  defp contents(%{type: :call_requested, data: %{tool: tool}}) when tool in @reads, do: [:meta]
  defp contents(%{type: :call_requested}), do: [:args, :meta]
  defp contents(%{type: :input_received}), do: [:content, :meta]
  defp contents(%{type: :call_finished}), do: [:value, :meta]
  defp contents(%{type: :custom_recorded}), do: [:data, :meta]
  defp contents(%{type: :assigns_changed}), do: [:assigns, :meta]
  defp contents(_entry), do: [:meta]

  # Without the process nobody knows what to take out, so this exits, and nothing is
  # written.
  defp kept(keeper, which),
    do: for({name, value} <- Keeper.values(keeper, which), do: {name, value.()})

  @doc """
  `term` without the secrets that are kept right now, for what doesn't go through the
  plugin, such as a piece for `emit`:

      context.emit.(Shifu.Secrets.redact(context, line))

  A value that is split over two pieces isn't found. It exits if the process of the
  plugin is gone, rather than returning what may hold a secret.
  """
  @spec redact(Context.t(), term()) :: term()
  def redact(%Context{thread: thread, line: line}, term),
    do: Redaction.redact(term, kept(keeper(thread), {:all, line}))

  @doc """
  What to add to the environment of a command, so that it doesn't get the variables
  that secrets come from:

      System.cmd("bash", ["-c", command], env: Shifu.Secrets.hidden_env(context))

  It exits if the processes of the plugin are gone, rather than letting the command
  have them.
  """
  @spec hidden_env(Context.t()) :: [{String.t(), nil}]
  def hidden_env(%Context{thread: thread}),
    do: for(variable <- Agent.get(env_name(thread), & &1), do: {variable, nil})

  @doc """
  The value a reference stands for, right now.

  A tool passes its `t:Shifu.Tool.Context.t/0`, and a process that a plugin brings along
  the `t:Shifu.thread/0` that `init` got. It reads by a call of its own and returns when that is
  done. The read of a call in the background is in the background as well.

  It can't be used in a callback of a plugin, `init` included: those must not call
  their Session.
  """
  @spec fetch(Context.t() | Shifu.thread(), Ref.t()) :: {:ok, term()} | {:error, error()}
  def fetch(context_or_thread, %Ref{kind: kind, name: name} = ref) do
    with :absent <- fetch_or_absent(context_or_thread, ref),
         do: {:error, {error(kind, :not_found), name}}
  end

  @doc false
  # For `Shifu.Model`, which goes without what is declared `optional` and not there.
  @spec fetch_or_absent(Context.t() | Shifu.thread(), Ref.t()) ::
          {:ok, term()} | :absent | {:error, error()}
  def fetch_or_absent(%Context{thread: thread, line: line, call_id: call_id}, %Ref{} = ref),
    do: fetch(thread, line, call_id, ref)

  def fetch_or_absent(thread, %Ref{} = ref), do: fetch(thread, "main", nil, ref)

  # The read is a call of the line that asks for it.
  defp fetch(thread, line, holder, %Ref{kind: kind, name: name}) do
    keeper = keeper(thread)
    key = {:app, "shifu:read:" <> Base.encode16(:crypto.strong_rand_bytes(12))}
    _no_keeper = with_keeper(fn -> Keeper.expect(keeper, key) end)

    args = if holder, do: %{name: name, for: holder}, else: %{name: name}
    background? = background?(thread, line, holder)
    opts = [id: elem(key, 1), meta: %{message: false}, background: background?, line: line]

    case Shifu.call(thread, "read_#{kind}", args, opts) do
      :ok ->
        read = %{thread: thread, line: line, keeper: keeper, key: key, holder: holder}
        await(Map.merge(read, %{kind: kind, name: name}))

      refused ->
        _gone = with_keeper(fn -> Keeper.take(keeper, key) end)
        refused(refused)
    end
  end

  defp refused({:rejected, :not_registered}), do: {:error, :not_configured}
  defp refused({:rejected, reason}), do: {:error, {:rejected, reason}}
  defp refused({:error, reason}), do: {:error, reason}

  # Until the keeper has the answer. Now and then it says that it hasn't, and then
  # the read may be over without one.
  defp await(read) do
    case with_keeper(fn -> Keeper.await(read.keeper, read.key) end) do
      :pending -> look(read, Shifu.status(read.thread, line: read.line))
      answer -> answered(answer, read)
    end
  end

  defp look(read, %{state: :ready, calls: calls}) do
    case Enum.find(calls, fn {_id, call} -> call.source == read.key end) do
      nil ->
        case with_keeper(fn -> Keeper.take(read.keeper, read.key) end) do
          :pending -> await(read)
          answer -> answered(answer, read)
        end

      {id, call} ->
        follow(read, calls, id, call)
        await(read)
    end
  end

  # It is being computed again, or its process is restarting.
  defp look(read, _not_now), do: await(read)

  # The call that reads may have moved to the background while the read was on its
  # way. Then the read moves along, so that no Run waits for it.
  defp follow(%{holder: holder, thread: thread, line: line}, calls, id, call) do
    if call.mode == :foreground and match?(%{^holder => %{mode: :background}}, calls),
      do: Shifu.background(thread, id, %{}, line: line)
  end

  defp answered({:ok, value}, _read), do: {:ok, value.()}
  defp answered(:none, _read), do: {:error, :cancelled}
  defp answered(:gone, read), do: answered({:error, :unavailable}, read)
  defp answered({:error, :absent}, _read), do: :absent
  defp answered({:error, why}, read), do: {:error, {error(read.kind, why), read.name}}

  defp error(:secret, :not_found), do: :secret_not_found
  defp error(:secret, :unavailable), do: :secret_unavailable
  defp error(:secret, :unknown), do: :unknown_secret
  defp error(:variable, :not_found), do: :variable_not_found
  defp error(:variable, :unavailable), do: :variable_unavailable
  defp error(:variable, :unknown), do: :unknown_variable

  # The session of a context is as of the request, so this asks for the mode now.
  defp background?(_thread, _line, nil), do: false

  defp background?(thread, line, holder) do
    status = Shifu.status(thread, line: line)
    match?(%{calls: %{^holder => %{mode: :background}}}, status)
  end

  defp keeper(thread), do: Shifu.Plugin.name(thread, __MODULE__)
  defp env_name(thread), do: Shifu.Plugin.name(thread, {__MODULE__, :env})

  # Names of environment variables, so nothing to hide.
  defp env_spec(thread, env) do
    %{id: :env, start: {Agent, :start_link, [Enum, :uniq, [env], [name: env_name(thread)]]}}
  end

  # The reason of an exit holds the arguments of the call, so it goes no further.
  defp with_keeper(fun) do
    fun.()
  catch
    :exit, _reason -> :gone
  end

  # The read

  defp tool(kind, named, redact?) do
    %Tool{
      name: "read_#{kind}",
      description: "Reads a #{kind}.",
      run: fn %{name: name} = args, context ->
        read(kind, named, name, context, redact? and kind == :secret, holder(args))
      end,
      internal: true
    }
  end

  defp read(kind, named, name, context, redact?, holder) do
    answer =
      case named do
        %{^name => {source, optional?}} -> absent(source(kind, name, source), optional?)
        _not_named -> {:error, :unknown}
      end

    %{source: key} = context.session.calls[context.call_id]

    answer = hidden(answer)
    kept = if redact?, do: to_keep(answer, name, context, holder)

    deliver = fn ->
      Keeper.deliver(keeper(context.thread), key, context.call_id, answer, kept)
    end

    case with_keeper(deliver) do
      :ok -> result(kind, name, answer)
      :gone -> {:error, :unavailable}
    end
  end

  # Before the value goes to whoever asked, so it is taken out from the start.
  defp to_keep({:ok, value}, name, context, holder) do
    warn_short(name, value.())
    Map.merge(%{name: name, value: value}, Scope.read(context.session.calls, holder))
  end

  defp to_keep({:error, _why}, _name, _context, _holder), do: nil

  defp warn_short(name, value) do
    if byte_size(value) < @short do
      Logger.warning(
        "the secret #{inspect(name)} is shorter than #{@short} bytes: " <>
          "taking it out may hit other text"
      )
    end
  end

  defp source(kind, name, source) do
    case Source.read(kind, source) do
      {:error, {_broken, what}} ->
        warn_broken(kind, name, what)
        {:error, :unavailable}

      answer ->
        answer
    end
  end

  # Recorded as not found, and told apart only for whoever can go without.
  defp absent({:error, :not_found}, true), do: {:error, :absent}
  defp absent(answer, _optional?), do: answer

  defp hidden({:ok, value}), do: {:ok, fn -> value end}
  defp hidden(error), do: error

  defp result(:secret, name, {:ok, _value}), do: {:ok, "[secret:#{name}]"}
  defp result(:variable, _name, {:ok, value}), do: {:ok, value.()}
  defp result(kind, _name, {:error, :unknown}), do: {:error, error(kind, :unknown)}
  defp result(_kind, _name, {:error, :absent}), do: {:error, :not_found}
  defp result(_kind, _name, error), do: error

  # The options and the check at the start

  defp parse!(opts) do
    unknown = Keyword.keys(opts) -- Keyword.keys(@options)

    if unknown != [],
      do: raise(ArgumentError, "unknown options for #{inspect(__MODULE__)}: #{inspect(unknown)}")

    Map.new(@options, fn {option, kind} ->
      {kind, Map.new(Keyword.get(opts, option, %{}), &named!(kind, &1))}
    end)
  end

  defp named!(kind, {name, source}) when is_binary(name),
    do: {name, Source.parse!(kind, name, source)}

  defp named!(kind, {_name, _source}),
    do: raise(ArgumentError, "the name of a #{kind} has to be a string")

  defp check!(named, redact?) do
    all = for {kind, entries} <- named, {name, entry} <- entries, do: {kind, name, entry}

    missing =
      all
      |> Task.async_stream(&check(&1, redact?),
        max_concurrency: max(length(all), 1),
        timeout: :infinity
      )
      |> Enum.flat_map(fn {:ok, missing} -> missing end)

    if missing != [],
      do: raise(ArgumentError, "not there: #{Enum.join(missing, ", ")}")
  end

  # Only the name comes back, never what the source has.
  defp check({kind, name, {source, optional?}}, redact?) do
    case Source.read(kind, source) do
      {:ok, value} when kind == :secret and redact? ->
        warn_short(name, value)
        []

      {:error, :not_found} when not optional? ->
        ["the #{kind} #{inspect(name)}"]

      {:error, :unavailable} ->
        Logger.warning("can't reach the source of the #{kind} #{inspect(name)}")
        []

      # That is no matter of waiting.
      {:error, {:undefined, what}} ->
        ["the #{kind} #{inspect(name)}, because #{what}"]

      {:error, {:broken, what}} ->
        warn_broken(kind, name, what)
        []

      _there_or_optional ->
        []
    end
  end

  defp warn_broken(kind, name, what),
    do: Logger.warning("the source of the #{kind} #{inspect(name)} broke: #{what}")
end
