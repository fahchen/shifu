defmodule Shifu.Plugins.Bash do
  @moduledoc """
  Lets a model run commands with `bash`.

      plugins: [{Shifu.Plugins.Bash, dir: "/srv/app", command_timeout: 120_000}, ...]

  > #### No sandbox {: .warning}
  >
  > A command can do whatever the system user can that runs the node: read and delete files
  > anywhere, use the network, and read the keys of that user. `Shifu.Plugins.default/1`
  > leaves this plugin out for that reason. Run the node in a container, or as a user who
  > can do little, or have a plugin of your own hold each call until somebody approves it,
  > in `c:Shifu.Plugin.check_entry/2`.

  The tool `bash` takes a `command` and returns `%{status: status, output: output}`, with what
  the command wrote to both stdout and stderr. A status other than 0 is a result like any
  other, not a failure of the call. The command has nothing to read on stdin.

  Whoever follows the Session gets the output while the command runs, as
  `{:notice, {:output, call_id, piece}}`, see `Shifu.subscribe/2`. A piece is a binary as it comes,
  which may end within a line or a character. The pieces are all of the output.

  > #### The pieces may hold secrets {: .warning}
  >
  > Only the result goes through `Shifu.Plugins.Secrets`, the pieces don't. If a command prints
  > a key, whoever follows the Session sees it. So don't store the pieces, write them to a log
  > or show them to somebody who may not know the keys. Take the result for that, which is on
  > the Tape once the command has ended.

  ## Options

    * `:dir` - where commands run, the directory of the node by default
    * `:command_timeout` - how many milliseconds a command may take, `:infinity` by default.
      `Shifu.set_timeout/3` changes it for one that runs.
    * `:max_output` - how many bytes of the output are in the result, 30,000 by default. Of
      a longer one it is the end.

  ## What ends with a command

  A stop, the time limit and a crash of what runs the call end the command and all that it has
  started. So does its own end: what it leaves behind in the background is ended as well. What
  has to go on, such as a server, runs in the foreground of a command whose call is in the
  background, see `Shifu.background/3`.

  They get a `SIGKILL`, so they can't clean up. One that has a process group of its own, as
  with `set -m`, `setsid` or a daemon, is only found while its parent is there. So it goes on if
  the command ends before it. The call doesn't wait for it, and leaves out what it prints later.

  ## Secrets

  With `Shifu.Plugins.Secrets` in the list of plugins, the variables that secrets come from are
  not in the environment of the command, see `Shifu.Plugins.Secrets.hidden_env/1`. That is no
  protection from a command that looks for them, for instance in `/proc`.
  """

  use Shifu.Plugin

  alias Shifu.Plugins.Bash.Output
  alias Shifu.Plugins.Options
  alias Shifu.Plugins.Secrets
  alias Shifu.Tool

  # The port closes stdin once the process that has opened it is gone, however that ended, so
  # somebody has to wait for that. With `-m` the command has a process group of its own.
  @script """
  pipe=$(mktemp -d) && mkfifo "$pipe/output" || exit 1
  exec 3<&0 2>/dev/null
  set -m
  cat "$pipe/output" &
  reader=$!
  exec 4>"$pipe/output"
  rm -r "$pipe"

  # Those that have a group of their own are found by their parents, while these are there.
  end_all() {
    kill -STOP -- -$command
    kill -KILL -- -$command $(ps -A -o pid= -o ppid= | awk -v top=$command '
      { parent[$1] = $2 }
      END {
        for (pid in parent) {
          up = pid
          while (up > 1 && up in parent && up != top) up = parent[up]
          if (up == top) print pid
        }
      }')
  }

  "$BASH" -c "$1" </dev/null >&4 2>&4 3<&- 4>&- &
  command=$!
  { cat <&3; end_all; } >/dev/null 4>&- &
  watcher=$!
  exec 3<&-
  wait $command
  status=$?
  end_all
  kill -KILL -- -$watcher

  # What is still there may have the output open for ever. A second is enough to read the rest.
  exec 4>&-
  for pause in 0.01 0.02 0.04 0.08 0.15 0.3 0.4; do
    kill -0 $reader || break
    sleep $pause
  done
  kill -KILL $reader
  exit $status
  """

  @impl Shifu.Plugin
  def init(_thread, opts) do
    opts = Options.validate!(opts, dir: ".", command_timeout: :infinity, max_output: 30_000)
    check!(Map.new(opts))

    bash = %Tool{
      name: "bash",
      description:
        "Runs a command with bash. Returns its exit status and the end of what it has printed. " <>
          "What it leaves running in the background is ended with it.",
      input_schema: %{
        type: "object",
        properties: %{command: %{type: "string"}},
        required: ["command"],
        additionalProperties: false
      },
      timeout: opts[:command_timeout],
      run: fn %{"command" => command}, context ->
        output = %Output{emit: context.emit, max: opts[:max_output]}
        run(command, opts[:dir], output, hidden(context))
      end
    }

    %{tools: [bash]}
  end

  defp check!(%{dir: dir, command_timeout: timeout, max_output: max}) do
    if not is_binary(dir), do: raise(ArgumentError, ":dir has to be a string")

    if not (timeout == :infinity or (is_integer(timeout) and timeout > 0)),
      do: raise(ArgumentError, ":command_timeout has to be :infinity or a positive integer")

    if not (is_integer(max) and max > 0),
      do: raise(ArgumentError, ":max_output has to be a positive integer")
  end

  defp run(command, dir, output, env) do
    args = ["-c", @script, "bash", command]
    {output, status} = System.cmd("bash", args, cd: dir, env: env, into: output)
    {:ok, %{status: status, output: Output.to_text(output)}}
  end

  # Without the plugin there is nobody to ask. If it is there and its process isn't, this
  # fails, rather than letting the command have them.
  defp hidden(%{thread: thread} = context) do
    %{plugins: plugins} = Shifu.status(thread)

    if Enum.any?(Map.keys(plugins), &(&1 == Secrets or match?({Secrets, _alias}, &1))),
      do: Secrets.hidden_env(context),
      else: []
  end
end
