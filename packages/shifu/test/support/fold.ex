defmodule Shifu.Fold do
  @moduledoc """
  Computes a Session from entries the way the kernel does, without a kernel.

  For testing a plugin's state: nothing is checked, asked about or started.
  """

  alias Shifu.Entry
  alias Shifu.Plugin
  alias Shifu.Session

  @at ~U[2026-12-23 12:30:00Z]

  @doc "The Session of an empty Tape, with the initial state of the plugins."
  @spec new([Plugin.spec()]) :: Session.t()
  def new(plugins) do
    private =
      for spec <- plugins, into: %{} do
        {plugin, id, opts} = parts(spec)
        {id, Map.get(init(plugin, opts), :private, %{})}
      end

    %{Session.new("s_1") | private: private}
  end

  defp init(plugin, opts),
    do: if(has?(plugin, :init), do: plugin.init(Shifu.thread("s_1"), opts), else: %{})

  defp has?(plugin, callback) do
    arity = Keyword.fetch!(Plugin.callbacks(), callback)
    Code.ensure_loaded?(plugin) and function_exported?(plugin, callback, arity)
  end

  @doc "Applies entries, which get the positions that come next, all written at the same time."
  @spec apply_entries(Session.t(), [Plugin.spec()], [Entry.t()], DateTime.t()) :: Session.t()
  def apply_entries(session, plugins, entries, at \\ @at) do
    Enum.reduce(entries, session, fn entry, session ->
      entry = Entry.put_position(entry, {session.line, session.number + 1}, at)
      apply_written(session, plugins, entry)
    end)
  end

  @doc "Applies an entry that has a position, of the line itself or of one it goes on from."
  @spec apply_written(Session.t(), [Plugin.spec()], Entry.t()) :: Session.t()
  def apply_written(session, plugins, entry) do
    plugins
    |> Enum.filter(&(&1 |> parts() |> elem(0) |> has?(:apply_entry)))
    |> Enum.reduce(Session.record(session, entry), &apply_plugin(&2, &1, entry))
    |> Session.prune(entry)
  end

  defp apply_plugin(session, spec, entry) do
    {plugin, id, _opts} = parts(spec)
    view = Session.view(session, id)
    Session.merge(session, id, plugin.apply_entry(view, entry))
  end

  defp parts({plugin, opts}) do
    {as, opts} = Keyword.pop(opts, :as)
    {plugin, if(as, do: {plugin, as}, else: plugin), opts}
  end

  defp parts(plugin), do: parts({plugin, []})
end
