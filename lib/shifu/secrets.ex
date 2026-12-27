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
  """

  use Shifu.Plugin

  require Logger

  alias Shifu.Secrets.Keeper
  alias Shifu.Secrets.Ref
  alias Shifu.Secrets.Source
  alias Shifu.Tool
  alias Shifu.Tool.Context

  @options [secrets: :secret, variables: :variable]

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
  def init(agent, opts) do
    named = parse!(opts)
    check!(named)

    %{
      tools: [tool(:secret, named.secret), tool(:variable, named.variable)],
      children: [{Keeper, name: keeper(agent)}]
    }
  end

  @doc """
  The value a reference stands for, right now.

  A tool passes its `t:Shifu.Tool.Context.t/0`, a process that a plugin brings along
  the name of the Session. It reads by a call of its own and returns when that is
  done. The read of a call in the background is in the background as well.

  It can't be used in a callback of a plugin, `init` included: those must not call
  their Session.
  """
  @spec fetch(Context.t() | Shifu.agent(), Ref.t()) :: {:ok, term()} | {:error, error()}
  def fetch(%Context{agent: agent, call_id: call_id}, %Ref{} = ref),
    do: fetch(agent, call_id, ref)

  def fetch(agent, %Ref{} = ref), do: fetch(agent, nil, ref)

  defp fetch(agent, holder, %Ref{kind: kind, name: name}) do
    keeper = keeper(agent)
    key = {:app, "shifu:read:" <> Base.encode16(:crypto.strong_rand_bytes(12))}
    _no_keeper = with_keeper(fn -> Keeper.expect(keeper, key) end)

    args = if holder, do: %{name: name, for: holder}, else: %{name: name}
    opts = [id: elem(key, 1), meta: %{message: false}, background: background?(agent, holder)]

    case Shifu.call(agent, "read_#{kind}", args, opts) do
      :ok ->
        await(%{agent: agent, keeper: keeper, key: key, holder: holder, kind: kind, name: name})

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
      :pending -> look(read, Shifu.status(read.agent))
      answer -> answered(answer, read)
    end
  end

  defp look(read, %{state: :ready, calls: calls}) do
    case Enum.find(calls, fn {_id, call} -> call.source == read.key end) do
      nil ->
        answered(with_keeper(fn -> Keeper.take(read.keeper, read.key) end), read)

      {id, call} ->
        follow(read, calls, id, call)
        await(read)
    end
  end

  # It is being computed again, or its process is restarting.
  defp look(read, _not_now), do: await(read)

  # The call that reads may have moved to the background while the read was on its
  # way. Then the read moves along, so that no Run waits for it.
  defp follow(%{holder: holder, agent: agent}, calls, id, call) do
    if call.mode == :foreground and match?(%{^holder => %{mode: :background}}, calls),
      do: Shifu.background(agent, id)
  end

  defp answered({:ok, value}, _read), do: {:ok, value.()}
  defp answered(:none, _read), do: {:error, :cancelled}
  defp answered(:gone, read), do: answered({:error, :unavailable}, read)
  defp answered({:error, why}, read), do: {:error, {error(read.kind, why), read.name}}

  defp error(:secret, :not_found), do: :secret_not_found
  defp error(:secret, :unavailable), do: :secret_unavailable
  defp error(:secret, :unknown), do: :unknown_secret
  defp error(:variable, :not_found), do: :variable_not_found
  defp error(:variable, :unavailable), do: :variable_unavailable
  defp error(:variable, :unknown), do: :unknown_variable

  # The session of a context is as of the request, so this asks for the mode now.
  defp background?(_agent, nil), do: false

  defp background?(agent, holder),
    do: match?(%{calls: %{^holder => %{mode: :background}}}, Shifu.status(agent))

  defp keeper(agent), do: Shifu.Plugin.name(agent, __MODULE__)

  # The reason of an exit holds the arguments of the call, so it goes no further.
  defp with_keeper(fun) do
    fun.()
  catch
    :exit, _reason -> :gone
  end

  # The read

  defp tool(kind, named) do
    %Tool{
      name: "read_#{kind}",
      description: "Reads a #{kind}.",
      run: fn %{name: name}, context -> read(kind, named, name, context) end,
      internal: true
    }
  end

  defp read(kind, named, name, context) do
    answer =
      case named do
        %{^name => {source, _optional?}} -> source(kind, name, source)
        _not_named -> {:error, :unknown}
      end

    %{source: key} = context.session.calls[context.call_id]

    case with_keeper(fn -> Keeper.deliver(keeper(context.agent), key, hidden(answer)) end) do
      :ok -> result(kind, name, answer)
      :gone -> {:error, :unavailable}
    end
  end

  defp source(kind, name, source) do
    case Source.read(kind, source) do
      {:error, :broken} ->
        warn_broken(kind, name)
        {:error, :unavailable}

      answer ->
        answer
    end
  end

  defp hidden({:ok, value}), do: {:ok, fn -> value end}
  defp hidden(error), do: error

  defp result(:secret, name, {:ok, _value}), do: {:ok, "[secret:#{name}]"}
  defp result(:variable, _name, {:ok, value}), do: {:ok, value}
  defp result(kind, _name, {:error, :unknown}), do: {:error, error(kind, :unknown)}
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

  defp check!(named) do
    all = for {kind, entries} <- named, {name, entry} <- entries, do: {kind, name, entry}

    missing =
      all
      |> Task.async_stream(&check/1, max_concurrency: max(length(all), 1), timeout: :infinity)
      |> Enum.flat_map(fn {:ok, missing} -> missing end)

    if missing != [],
      do: raise(ArgumentError, "not there: #{Enum.join(missing, ", ")}")
  end

  # Only the name comes back, never what the source has.
  defp check({kind, name, {source, optional?}}) do
    case Source.read(kind, source) do
      {:error, :not_found} when not optional? ->
        ["the #{kind} #{inspect(name)}"]

      {:error, :unavailable} ->
        Logger.warning("can't reach the source of the #{kind} #{inspect(name)}")
        []

      {:error, :broken} ->
        warn_broken(kind, name)
        []

      _there_or_optional ->
        []
    end
  end

  defp warn_broken(kind, name),
    do: Logger.warning("the source of the #{kind} #{inspect(name)} broke")
end
