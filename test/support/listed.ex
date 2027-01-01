defmodule Shifu.Listed do
  @moduledoc """
  Plugins and helpers for the tests of the list of plugins on the Tape.

  Options go on the Tape, so tests wrap those with functions or pids in
  `Shifu.Held.name/1`.
  """

  alias Shifu.Tape

  defmodule Counter do
    @moduledoc "Counts the inputs, `:step` at a time."
    use Shifu.Plugin

    alias Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, opts), do: %{private: %{step: Keyword.get(opts, :step, 1), count: 0}}

    @impl Shifu.Plugin
    def apply_entry(%{private: private} = session, %{type: :input_received}) do
      session
      |> Plugin.put_private(:count, private.count + private.step)
      |> Plugin.assign(:counted, private.count + private.step)
    end

    def apply_entry(session, _entry), do: session
  end

  @doc "Starts the Session of a test with just these options, and waits until it is up."
  @spec open(map(), keyword()) :: {:ok, Shifu.session()} | {:error, term()}
  def open(context, opts \\ []) do
    defaults = [id: context.id, tape: context.storage, plugin_restart_delay: 200]

    with {:ok, session} <- Shifu.start_session(Keyword.merge(defaults, Shifu.Held.name(opts))) do
      Shifu.SessionCase.await(fn -> caught_up?(session) end)
      {:ok, session}
    end
  end

  @doc "Whether the Session has applied all that is on the Tape."
  @spec caught_up?(Shifu.session()) :: boolean()
  def caught_up?(session),
    do: match?(%{behind: 0, state: state} when state != :starting, Shifu.status(session))

  @doc "The lists of plugins on the Tape, without options."
  @spec lists(map()) :: [[module() | {module(), atom()}]]
  def lists(context) do
    Enum.map(changes(context), fn data -> Enum.map(data.plugins, &id/1) end)
  end

  defp id({module, opts}), do: if(opts[:as], do: {module, opts[:as]}, else: module)

  @doc "The data of each `:plugins_changed` entry of the main line."
  @spec changes(map()) :: [map()]
  def changes(context) do
    {:ok, lines} = Tape.read(context.tape)
    for %{type: :plugins_changed, data: data} <- Map.get(lines, "main", []), do: data
  end
end
