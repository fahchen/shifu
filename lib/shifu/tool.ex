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
    * `:timeout` - how many milliseconds `run` may take, `:infinity` by default
    * `:background` - whether a call belongs to the background from the start, so
      that no Run waits for it. `false` by default. A single call may say otherwise,
      see below.
    * `:internal` - whether models don't get to see the tool, `false` by default

  The schema `%{}` allows anything, also what is not JSON. A Session reads its tools
  once, when it starts.

  ## Running

  `run` is a plain function, or `:fork`, see below. The Session runs it in a process of its own and looks
  after that: it writes how the call ended, also if the function breaks or takes too
  long, and kills the process if the call is stopped. See `t:Shifu.Entry.outcome/0`.

  A call runs once. Whether there is another try is up to the plugins, and that is a
  new call.

  The process doesn't outlive its node. What takes longer than that goes on
  elsewhere: `run` starts it and returns how to find it, and the news come in as an
  input or a custom entry.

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

  ## A tool that opens a fork

  With `run: :fork` nothing runs. A call of such a tool opens a fork, as
  `Shifu.fork/3` does: it is told the argument `"task"`, goes on with the
  conversation unless `"blank"` is `true`, and `"config"` names a setup for it. The
  call is in the background if `"background"` is `true`. What the fork concludes is
  the result of the call. See `Shifu.Forking`.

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

  A crash and a refusal are both an `:error`. A plugin that wants to call the tool
  again by itself, because nothing has happened, needs a reason that only the tool
  uses, such as `{:error, {:not_sent, reason}}`.

  Return `{:unknown, reason}` only where there is no telling, for instance because a
  request to a service got no answer.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Tool.Context

  @typedoc """
  Runs a call.

    * `{:ok, value}` - it is done. `:ok` is short for `{:ok, nil}`.
    * `{:error, reason}` - it failed
    * `{:unknown, reason}` - there is no telling whether it was done

  These tuples may have `assigns: %{key => value}` as a third element.

    * `{:rewind, to, text}` - takes the Session back, as `Shifu.rewind/3` does, and
      leaves `text` there as an input. The Run goes on. `to` is a position on the
      path of the line, `{"main", 0}` for a blank start, or `:last_input`, which is right after the last
      input that no rewind has left. It waits for the other calls of the Run. If it
      can't be done, nothing goes back and the call is an `:error`: `:busy` with a
      call in the background, or with another such call before it,
      `:in_background` if this one is, `{:no_such_position, to}`, `:no_input`,
      `:stopped`, `:new_input` if an input has come that whoever asked for the call
      hasn't seen, the reason of a plugin that denies the text, or what kept a
      plugin from starting. See `Shifu.Forking`.
  """
  @type run :: (args :: term(), Context.t() -> result())

  @type result ::
          :ok
          | {:ok | :error | :unknown, term()}
          | {:ok | :error | :unknown, term(), [{:assigns, map()}]}
          | {:rewind, Entry.from() | :last_input, String.t()}

  typed_structor do
    field :name, String.t(), enforce: true
    field :description, String.t()
    field :input_schema, map()
    field :output_schema, map(), default: %{}
    field :run, run() | :fork, enforce: true
    field :timeout, timeout(), default: :infinity
    field :background, boolean(), default: false
    field :internal, boolean(), default: false
  end
end
