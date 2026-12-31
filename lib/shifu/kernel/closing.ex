defmodule Shifu.Kernel.Closing do
  @moduledoc """
  Finds out whether something of a line has broken, or the line is closing.

  A process that is gone doesn't tell. So its watcher asks the
  `Shifu.Kernel.BranchSupervisor`, which answers only if it isn't closing: then something
  broke. If it is, nobody hears of it, and nothing is to be done or written.

  The question is a message, because a supervisor that closes may be waiting for the very
  process that asks.
  """

  alias Shifu.Kernel.Names

  @typedoc "The questions that aren't answered yet, each with a label of who asked."
  @opaque t :: :gen_server.request_id_collection()

  @doc "Nothing is asked."
  @spec new() :: t()
  def new, do: :gen_server.reqids_new()

  @doc "Asks whether the line is closing. `label` comes back with the answer."
  @spec ask(t(), Names.line(), label :: term()) :: t()
  def ask(asked, line, label) do
    supervisor = Names.via({:branch_supervisor, line})
    :gen_server.send_request(supervisor, :count_children, label, asked)
  end

  @doc """
  Whether a message is an answer: `{:broke, label, asked}` if the line isn't closing,
  `{:closing, asked}` if it is, and `:none` for any other message.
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
