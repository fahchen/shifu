defmodule Shifu.Kernel.Snapshot do
  @moduledoc """
  A Session as it is stored, to save reading the whole Tape.

  It only counts for the code and configuration it was made with: the same
  plugins in the same order, with the same aliases and options and compiled from the same
  code. Otherwise the Session is computed from the start of the Tape.

  Code a plugin calls in other modules isn't covered. Change an option of the
  plugin, such as a version number, when such a change affects its state.
  """

  alias Shifu.Kernel.Config
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.State
  alias Shifu.Session

  # Goes up with every change to the Session or to the rules for its fields.
  @format 3

  @doc "Packs the state, unless a plugin is skipped and its part is out of date."
  @spec pack(State.t()) :: {:ok, term()} | :error
  def pack(%State{skipped: skipped}) when skipped != %{}, do: :error

  def pack(%State{} = state),
    do:
      {:ok, %{format: @format, plugins: fingerprint(state.config), session: without_tools(state)}}

  # They come from the plugins, not from the Tape.
  defp without_tools(state), do: %{state.session | tools: %{}}

  @doc "The state with the Session of a snapshot, if it still counts."
  @spec unpack(State.t(), term()) :: {:ok, State.t()} | :error
  def unpack(%State{} = state, %{format: @format, plugins: plugins, session: %Session{} = session}) do
    if plugins == fingerprint(state.config) and session.id == state.session.id,
      do: {:ok, %{state | session: %{session | tools: state.session.tools}}},
      else: :error
  end

  def unpack(%State{}, _other), do: :error

  @doc """
  The list of plugins as of the last entry a snapshot covers, and the position of that
  one. It comes from the Tape alone, so it counts for any configuration.
  """
  @spec list(term(), String.t()) ::
          {:ok, Shifu.Entry.position() | 0, PluginList.t() | nil} | :error
  def list(%{format: @format, session: %Session{id: id} = session}, id),
    do: {:ok, session.position, session.configured}

  def list(_other, _id), do: :error

  # Options may hold secrets, so only a hash of them is stored here. The list of
  # plugins in the Session has them as they are on the Tape.
  defp fingerprint(%Config{plugins: plugins}) do
    Enum.map(plugins, fn plugin ->
      opts = :erlang.md5(:erlang.term_to_binary(plugin.opts))
      {PluginConfig.id(plugin), plugin.module.module_info(:md5), opts, plugin.on_crash}
    end)
  end
end
