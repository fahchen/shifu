defmodule Shifu.Kernel.Snapshot do
  @moduledoc """
  A Session as it is stored, to save reading the whole Tape.

  It only counts for the code and configuration it was made with: the same
  plugins in the same order, with the same options and compiled from the same
  code. Otherwise the Session is computed from the start of the Tape.

  Code a plugin calls in other modules isn't covered. Change an option of the
  plugin, such as a version number, when such a change affects its state.
  """

  alias Shifu.Kernel.Config
  alias Shifu.Kernel.State
  alias Shifu.Session

  # Goes up with every change to the Session or to the rules for its fields.
  @format 1

  @doc "Packs the state, unless a plugin is broken and its part is out of date."
  @spec pack(State.t()) :: {:ok, term()} | :error
  def pack(%State{broken: broken}) when broken != %{}, do: :error

  def pack(%State{} = state),
    do: {:ok, %{format: @format, plugins: fingerprint(state.config), session: state.session}}

  @doc "The state with the Session of a snapshot, if it still counts."
  @spec unpack(State.t(), term()) :: {:ok, State.t()} | :error
  def unpack(%State{} = state, %{format: @format, plugins: plugins, session: %Session{} = session}) do
    if plugins == fingerprint(state.config) and session.id == state.session.id,
      do: {:ok, %{state | session: session}},
      else: :error
  end

  def unpack(%State{}, _other), do: :error

  # Options may hold secrets, so only a hash of them is stored.
  defp fingerprint(%Config{plugins: plugins}) do
    Enum.map(plugins, fn plugin ->
      opts = :erlang.md5(:erlang.term_to_binary(plugin.opts))
      {plugin.module, plugin.module.module_info(:md5), opts, plugin.on_crash}
    end)
  end
end
