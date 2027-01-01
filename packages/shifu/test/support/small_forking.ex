defmodule Shifu.SmallForking do
  @moduledoc """
  The tools of a model for forks and to go back, for the tests of the kernel. They have the
  names and arguments of those in `shifu_plugins`, and do no more than the kernel needs.

  A mark is after the calls of the answer that made it.
  """

  use Shifu.Plugin

  alias Shifu.Entry
  alias Shifu.Tool

  @forks [{"fork", :fork}, {"continue_fork", :continue}, {"close_fork", :close}]

  @impl Shifu.Plugin
  def init(_thread, _opts) do
    forks = for {name, run} <- @forks, do: tool(name, run)
    tools = [tool("mark", fn _args, _context -> :ok end), tool("rewind", &go_back/2) | forks]
    %{tools: tools, private: %{naming: []}}
  end

  defp tool(name, run), do: %Tool{name: name, input_schema: %{type: "object"}, run: run}

  defp go_back(%{"summary" => summary, "to" => name}, context),
    do: {:rewind, context.session.assigns.marks[name], summary}

  defp go_back(%{"summary" => summary}, _context), do: {:rewind, :last_input, summary}

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_finished, data: data} = entry) do
    case session.calls[data.call_id] do
      %{tool: "mark", args: %{"name" => name}} ->
        session |> put_private(:naming, [name | session.private.naming]) |> place(entry)

      _other ->
        place(session, entry)
    end
  end

  defp place(%{private: %{naming: names}} = session, entry) do
    if names == [] or busy?(session) do
      session
    else
      marks = Map.new(names, &{&1, Entry.position(entry)})
      earlier = Map.get(session.assigns, :marks, %{})
      session |> assign(:marks, Map.merge(earlier, marks)) |> put_private(:naming, [])
    end
  end
end
