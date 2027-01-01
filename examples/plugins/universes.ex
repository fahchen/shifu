defmodule Shifu.Examples.Universes do
  @moduledoc """
  Asks the same thing in several forks at once, and goes on with the one that is chosen.

      {:ok, from} = Universes.split(session, "q1", "Name my project", ["down-to-earth", "poetic"])
      # Each fork ends in a `:call_finished` with its answer.
      :ok = Universes.adopt(session, "3")
      # Or none of them, as if nobody had asked:
      :ok = Shifu.rewind(session, "none", from)

  This is no plugin, but what an application does with `Shifu.fork/3` and `Shifu.rewind/4`.
  Nothing but the answer of a fork comes back to the main line by itself. `adopt/2` has the
  main line go on from the end of the fork instead, with all that it remembers.

  See `scripts/universes.exs`.
  """

  @doc """
  Opens a fork for each style, all from where the main line is now.

  The source of the call that stands for a fork is `{:app, {id, style}}`, and its number is the
  name of the fork. The Session has to be `:ready`, and
  the main line idle. Returns the position that the forks go on from.
  """
  @spec split(Shifu.session(), term(), String.t(), [String.t()]) ::
          {:ok, Shifu.Entry.from()}
  def split(session, id, text, styles) do
    # Without it, each fork would have the ones before it in its conversation.
    from = Shifu.status(session).position

    refs =
      for style <- styles do
        {:ok, ref} =
          Shifu.fork(session, "#{text}\n\nStyle: #{style}", id: {id, style}, from: from)

        ref
      end

    Enum.each(refs, &(:ok = Shifu.await_reply(&1)))
    {:ok, from}
  end

  @doc """
  Has the main line go on from the end of a fork that has answered.

  The fork ends with that. So do the others of its `split/4`, as they were opened after the
  position that the main line goes back to.
  """
  @spec adopt(Shifu.session(), Shifu.Entry.line()) :: :ok | {:error, term()}
  def adopt(session, line) do
    %{position: position} = Shifu.status(session, line: line)
    Shifu.rewind(session, {:adopt, line}, position)
  end
end
