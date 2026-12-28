defmodule Shifu.Kernel.Snapshot do
  @moduledoc """
  A Session as it is stored, to save reading the whole Tape.

  It only counts for the code and configuration it was made with: the same
  plugins in the same order, with the same aliases and options and compiled from the same
  code. Otherwise the Session is computed from the start of the Tape.

  It also only counts for a line whose path it is on: what its line had applied up to
  its position has to be what that path has up to there. `Shifu.Kernel.Storage`
  checks that.

  An adapter may read `position`, the last one the snapshot covers, to find one that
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
  @format 5

  @doc "Packs the state, unless a plugin is skipped and its part is out of date."
  @spec pack(State.t()) :: {:ok, term()} | :error
  def pack(%State{skipped: skipped}) when skipped != %{}, do: :error

  def pack(%State{} = state),
    do:
      {:ok,
       %{
         format: @format,
         position: state.session.position,
         plugins: fingerprint(state.config),
         session: without_tools(state),
         lines: state.lines
       }}

  # They come from the plugins, not from the Tape.
  defp without_tools(state), do: %{state.session | tools: %{}}

  @doc """
  The state with the Session of a snapshot, if it still counts. It is still the
  Session of the line that the snapshot was made on.
  """
  @spec unpack(State.t(), term()) :: {:ok, State.t()} | :error
  def unpack(%State{} = state, %{format: @format, plugins: plugins} = snapshot) do
    %{session: %Session{} = session, lines: %Lines{} = lines} = snapshot

    if plugins == fingerprint(state.config) and session.id == state.session.id do
      session = %{session | tools: state.session.tools}
      {:ok, %{state | session: session, lines: lines}}
    else
      :error
    end
  end

  def unpack(%State{}, _other), do: :error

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
