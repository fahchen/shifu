defmodule Shifu.Tool do
  @moduledoc """
  What a call runs. Plugins bring tools, see `c:Shifu.Plugin.init/2`.

      %Shifu.Tool{
        name: "search",
        description: "Searches the documentation.",
        input_schema: %{
          type: "object",
          properties: %{query: %{type: "string"}},
          required: ["query"]
        },
        output_schema: %{type: "array", items: %{type: "string"}},
        run: fn %{"query" => query}, _context -> {:ok, MyApp.Docs.search(query)} end
      }

  ## Fields

  Required:

    * `:name` - what calls use, and all that is written to the Tape
    * `:run` - does the work, see `t:run/0`
    * `:input_schema` - a JSON Schema for the arguments. They are checked before the
      call is written, and are JSON with strings as keys. Atoms as keys, as a
      plugin may write them, are turned into strings before that. Models learn from it what to
      send, so a Session with a tool that has none doesn't start. An `:internal` tool
      doesn't need one, and then takes any arguments.

  Optional:

    * `:output_schema` - a JSON Schema for the value that `run` returns. It is
      checked in the form it has as JSON, so atoms count as strings. What is
      written is the value itself. A value that doesn't match makes the call an
      `:error`, and is kept in its reason. Without one, any value will do.
    * `:description` - what the tool is for, in words for a model
    * `:timeout` - how many milliseconds each try of `run` may take, `:infinity` by
      default. `Shifu.set_timeout/3` changes it for a call that runs.
    * `:max_retries` - how often `run` is tried again if it fails. 0 by default, because
      it may have done something by then. See below.
    * `:retry_delay` - how many milliseconds to wait before the second try, 200 by
      default. It doubles with every further failure.
    * `:max_retry_delay` - the longest wait in milliseconds, 60,000 by default. It doesn't
      shorten a `:retry_delay` that is longer.
    * `:resend` - whether a call that was cut off by a crash or a restart is always run
      again, as if nothing had happened. `false` by default. It is for a request that
      changes nothing, such as one to a model.
    * `:background` - whether a call belongs to the background from the start, so
      that no Run waits for it. `false` by default. A single call may say otherwise,
      see below.
    * `:internal` - whether models don't get to see the tool, `false` by default

  The schema `%{}` allows anything, also what is not JSON. A Session reads its tools
  once, when it starts.

  ## Running

  `run` is a plain function, or says what is to be done about a fork, see below. The Session runs it in a process of
  its own and looks after that: it writes how the call ended, also if the function breaks
  or takes too long, and kills the process if the call is stopped. See
  `t:Shifu.Entry.outcome/0`.

  If what Shifu runs the plugin of the tool with breaks, see `Shifu.Plugin`, its calls end
  with that, as `{:error, {:plugin_crashed, plugin}}`.

  A call doesn't outlive its node, nor a crash of its line. Then nobody knows what it did,
  and it is `:unknown` with `:lost`, unless the tool has `:resend`, or another try left by its
  `:max_retries`: then it runs again. What takes longer than that goes on elsewhere: `run`
  starts it and returns how to find it, and the news come in as an input or a custom entry.

  ## Trying again

  A call runs once, unless its tool has `:max_retries`. Write that only for what is safe
  to do twice, such as reading a file. An exception, an exit, an `{:error, reason}`, a value
  that doesn't match and a time limit are failures, and part of the work may have been done
  each time. `{:unknown, reason}` is not tried again.

  However often it runs, it is one call with one outcome on the Tape, that of the last
  try, and `Shifu.Tool.Context.idempotency_key/1` stays the same. Subscribers get the notice
  `{:retrying, call_id, reason}` before each further one. A stop ends the wait for it at once.

  The reason may say whether that is any use, see `t:failure/0`.

  Any other try is up to the plugins, and is a new call.

  ## Processes of a tool

  Processes that `run` starts are its own business. If one crashes, Erlang writes a
  report to the log, and that may hold the arguments of its functions. The kernel
  can't prevent it.

  ## In the background or not

  `:background` is what goes for calls that don't say anything themselves. One that
  a plugin proposes or the application starts can have a `:background` of its own:

      Shifu.Plugin.call("run_tests", %{}, background: true)

  A model only knows arguments. To let it choose, give the tool an argument for that,
  and have the plugin that brings the tool go by it:

      input_schema: %{
        type: "object",
        properties: %{
          command: %{type: "string"},
          background: %{
            type: "boolean",
            description: "Don't wait for it, for instance for a server. The result comes later."
          }
        },
        required: ["command"]
      }

      def prepare_entry(_session, %{data: %{tool: "bash", args: %{"background" => choice}}} = entry)
          when is_boolean(choice),
          do: put_in(entry.data.background, choice)

  A plugin that wants the Run to wait changes it back there, or denies the call in
  `c:Shifu.Plugin.check_entry/2`.

  ## A tool that is about a fork

  With `run: :fork` nothing runs. A call of such a tool opens a fork, as
  `Shifu.fork/3` does: it is told the argument `"task"`, goes on with the
  conversation unless `"blank"` is `true`, and `"config"` names a setup for it. The
  call is in the background if `"background"` is `true`. What the fork concludes is
  the result of the call.

  With `run: :continue` a call gives the fork `"line"` another `"task"`, and its result is
  what the fork concludes then. With `run: :close` it closes the fork `"line"`, which can't go
  on after that. Both are only for forks that the line of the call has opened. See
  `Shifu.Plugins.Forking`.

  ## A tool that uses another one

  `call/4` runs another tool from inside of this one, and waits for how that ends:

      run: fn %{"path" => path}, context ->
        case Shifu.Tool.call(context, "read_file", %{path: path}) do
          {:ok, {:ok, text}} -> {:ok, summary(text)}
          other -> {:error, other}
        end
      end

  It is a call like any other: plugins are asked, it is on the Tape, and a stop ends it. It
  doesn't wait for the next Run, and belongs to whatever this call belongs to: it moves to the
  background along with it, and is stopped with it. If this call ends or is tried again before
  the other one has ended, that is stopped, too. The model doesn't see it.

  ## Setting values

  A tool can set values in `assigns` of the Session, for plugins, other tools and the
  application:

      run: fn %{"title" => title}, _context -> {:ok, "done", assigns: %{title: title}} end

  They are written together with the result, or not at all: not if the call is stopped
  first, and not if a plugin denies the result. A plugin that denies the values
  denies the result with them. The model doesn't see them.

  `context.session` is the Session as of the request, and other calls run at the same
  time. If two of them read a number and each sets it to one more, one is lost. What
  depends on the value before belongs into the result, for a plugin to count in
  `c:Shifu.Plugin.apply_entry/2`.

  ## Side effects

  A call that failed, was cancelled or has an unknown outcome may have done part of
  its work. A tool that can tell should say so in the reason.

  A crash and a refusal are both an `:error`, and both are tried again with
  `:max_retries`. To try again only if nothing has happened, leave that out and return a
  reason that only the tool uses, such as `{:error, {:not_sent, reason}}`, for a plugin to
  call the tool again.

  Return `{:unknown, reason}` only where there is no telling, for instance because a
  request to a service got no answer.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Options
  alias Shifu.Tool.Context

  @call_schema Options.schema!(meta: [type: {:custom, Options, :map, []}, default: %{}])

  @typedoc """
  Runs a call.

    * `{:ok, value}` - it is done. `:ok` is short for `{:ok, nil}`.
    * `{:error, reason}` - it failed
    * `{:unknown, reason}` - there is no telling whether it was done

  These tuples may have `assigns: %{key => value}` as a third element.

    * `{:rewind, to, text}` - takes the Session back, as `Shifu.rewind/3` does, and
      leaves `text` there as an input, which opens the next Run. `to` is a position on the
      path of the line, `{"main", 0}` for a blank start, or `:last_input`, which is right
      after the last input that no rewind has left. It waits for the other calls of the Run. If it
      can't be done, nothing goes back and the call is an `:error`: `:busy` with a
      call in the background, with another such call before it, or if this one was asked for
      from inside of another,
      `:in_background` if this one is, `{:no_such_position, to}`, `:no_input`,
      `:stopped`, the reason of a plugin that denies the text, or what kept a
      plugin from starting. See `Shifu.Plugins.Forking`.
  """
  @type run :: (args :: term(), Context.t() -> result())

  @type result ::
          :ok
          | {:ok | :error | :unknown, term()}
          | {:ok | :error | :unknown, term(), [{:assigns, map()}]}
          | {:rewind, Entry.from() | :last_input, String.t()}

  @typedoc """
  The reason of an error, as in `{:error, reason}`.

  Only the tool knows what went wrong. So it may say in the reason what that means for the
  same call, if the tool has `:max_retries`:

    * `{:no_retry, reason}` - it would fail again, for example because a key is wrong
    * `{:retry_after, milliseconds, reason}` - it is no use before that time, for example
      because of a rate limit. If that is longer than `:max_retry_delay`, there is no other
      try.

  After any other reason it is tried again, see `:retry_delay`.
  """
  @type failure ::
          {:no_retry, reason :: term()}
          | {:retry_after, non_neg_integer(), reason :: term()}
          | term()

  typed_structor do
    field :name, String.t(), enforce: true
    field :description, String.t()
    field :input_schema, map()
    field :output_schema, map(), default: %{}
    field :run, run() | :fork | :continue | :close, enforce: true
    field :timeout, timeout(), default: :infinity
    field :max_retries, non_neg_integer(), default: 0
    field :retry_delay, non_neg_integer(), default: 200
    field :max_retry_delay, non_neg_integer(), default: 60_000
    field :resend, boolean(), default: false
    field :background, boolean(), default: false
    field :internal, boolean(), default: false
  end

  @doc """
  Runs another tool from inside of the one whose context this is, see above.

  It waits until that has ended, for as long as it takes. `{:ok, {outcome, value}}` is how,
  see `t:Shifu.Entry.outcome/0`. `{:rejected, reason}` means that a plugin denied it or that
  it is a mistake, as with `Shifu.push/3`. The source of the call is `{:call, call_id}`.

  `:meta` is a map that is written with the call.
  """
  @spec call(Context.t(), String.t(), term(), meta: map()) ::
          {:ok, {Entry.outcome(), term()}} | {:rejected, term()} | {:error, term()}
  def call(%Context{} = context, tool, args, opts \\ []) do
    opts = Options.validate!(opts, @call_schema)
    entry = Entry.call_requested(tool, args, source: {:call, context.call_id})
    Shifu.call_now(context.thread, context.line, put_in(entry.data.meta, opts[:meta]))
  end
end
