defmodule Shifu.Caller do
  @moduledoc """
  A small loop for tests. It proposes the calls in its option `:calls` once in
  every Run, waits for the foreground, and finishes the Run.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init_session(session, opts),
    do: session |> put_private(:calls, opts[:calls]) |> put_private(:asked, [])

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_requested, data: data}),
    do: put_private(session, :asked, [data.source | session.private.asked])

  def apply_entry(session, %{type: :run_finished}), do: put_private(session, :asked, [])
  def apply_entry(session, _entry), do: session

  @impl Shifu.Plugin
  def next_step(%{run: nil}), do: :pass

  def next_step(session) do
    left =
      for {{name, args, opts}, index} <- Enum.with_index(session.private.calls),
          index not in session.private.asked,
          do: call(name, args, [source: index] ++ opts)

    cond do
      left != [] -> {:propose, left}
      busy?(session) -> {:wait, :calls}
      true -> {:propose, [run_finished()]}
    end
  end
end
