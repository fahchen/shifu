defmodule Shifu.Kernel.Closing do
  @moduledoc """
  Finds out whether something of a line has broken, or was ended by its supervisor.

  A process that is gone doesn't tell. So its watcher asks the supervisor of that process,
  or the `Shifu.Kernel.SessionSupervisor` above that, which answers only if it isn't ending
  itself: then something broke. If it is, nobody hears of it, and nothing is to be done or
  written.

  The question is a message, because a supervisor that closes may be waiting for the very
  process that asks.
  """

  alias Shifu.Kernel.Names

  @typedoc "The questions that aren't answered yet, each with a label of who asked."
  @opaque t :: :gen_server.request_id_collection()

  @doc "Nothing is asked."
  @spec new() :: t()
  def new, do: :gen_server.reqids_new()

  @doc "Asks a supervisor of the line whether it is ending. `label` comes back with the answer."
  @spec ask(t(), {:session | :workers, Names.line()}, label :: term()) :: t()
  def ask(asked, supervisor, label),
    do: :gen_server.send_request(Names.via(supervisor), :count_children, label, asked)

  @doc """
  Whether a message is an answer: `{:broke, label, asked}` if the supervisor isn't
  ending, `{:closing, asked}` if it is, and `:none` for any other message.
  """
  @spec answer(t(), message :: term()) :: {:broke, term(), t()} | {:closing, t()} | :none
  def answer(asked, message) do
    case :gen_server.check_response(message, asked, true) do
      {{:reply, _counts}, label, asked} -> {:broke, label, asked}
      {{:error, _gone}, _label, asked} -> {:closing, asked}
      _not_an_answer -> :none
    end
  end
end
