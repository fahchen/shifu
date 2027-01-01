defmodule Shifu.Kernel.Snapshot do
  @moduledoc """
  A Session as it is stored, to save reading the whole Tape.

  It only counts for the code and configuration it was made with: the same
  plugins in the same order, with the same aliases and options and compiled from the same
  code. Otherwise the Session is computed from the start of the Tape.

  It is always of the main line. It also counts for a fork, or for the main line after a
  rewind, if it is on the path: what the main line had applied up to there has to be what
  that path has up to there. `Shifu.Kernel.Storage` checks that.

  An adapter may read `number`, the last one the snapshot covers, to find one that
  is early enough. The rest is for the kernel.

  Code a plugin calls in other modules isn't covered. Change an option of the
  plugin, such as a version number, when such a change affects its state.
  """

  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.State
  alias Shifu.Session

  # Goes up with every change to the Session or to the rules for its fields.
  @format 10

  # What the kernel knows of the line besides.
  @of_line [:last_run, :restarts, :closed?]

  @doc "Packs the state, unless a plugin is skipped and its part is out of date."
  @spec pack(State.t()) :: {:ok, term()} | :error
  def pack(%State{skipped: skipped}) when skipped != %{}, do: :error

  def pack(%State{} = state),
    do:
      {:ok,
       %{
         format: @format,
         number: state.session.number,
         plugins: fingerprint(state.config),
         session: without_tools(state),
         lines: state.lines,
         last_input: state.last_input,
         line: Map.take(state, @of_line)
       }}

  # They come from the plugins, not from the Tape.
  defp without_tools(state), do: %{state.session | tools: %{}}

  @doc """
  The state with the Session of a snapshot, if it still counts. For a fork, what is of
  the main line alone is left out of that.
  """
  @spec unpack(State.t(), term()) :: {:ok, State.t()} | :error
  def unpack(%State{} = state, %{format: @format, plugins: plugins} = snapshot) do
    %{session: %Session{} = session, lines: %Lines{} = lines, line: known} = snapshot

    if plugins == fingerprint(state.config) and session.id == state.session.id do
      state = if session.line == state.session.line, do: struct!(state, known), else: state
      session = of_line(%{session | tools: state.session.tools}, state.session.line)
      {:ok, %{state | session: session, lines: lines, last_input: snapshot.last_input}}
    else
      :error
    end
  end

  def unpack(%State{}, _other), do: :error

  defp of_line(%Session{line: line} = session, line), do: session
  defp of_line(session, line), do: %{session | line: line, number: 0, ids: %{}}

  @doc """
  The Session and the lines of a snapshot of the Session with that ID, for what comes
  from the Tape alone, such as the list of plugins. So it counts for any
  configuration.
  """
  @spec peek(term(), String.t()) :: {:ok, Session.t(), Lines.t()} | :error
  def peek(%{format: @format, session: %Session{id: id} = session, lines: lines}, id),
    do: {:ok, session, lines}

  def peek(_other, _id), do: :error

  # Options may hold secrets, so only a hash of them is stored here. The list of
  # plugins in the Session has them as they are on the Tape.
  defp fingerprint(%Config{plugins: plugins}) do
    Enum.map(plugins, fn plugin ->
      opts = :erlang.md5(:erlang.term_to_binary(plugin.opts))
      {PluginConfig.id(plugin), plugin.module.module_info(:md5), opts, plugin.on_crash}
    end)
  end
end
