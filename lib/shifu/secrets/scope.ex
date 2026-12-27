defmodule Shifu.Secrets.Scope do
  @moduledoc false
  # For how long what a read got is taken out of entries.
  #
  # The plugin keeps the reads on the Session, to know which count without asking
  # anybody. The process that has their values keeps them the same way, to drop
  # those that don't count any more. Both go by these rules.
  #
  # A value belongs to the open Run, unless the call that asked for it is in the
  # background: then it counts until that one has its outcome.

  alias Shifu.Entry
  alias Shifu.Session.Call

  @typedoc """
  By the position of the read's request: the call that asked for it, if a call did,
  and whether that one is in the background.
  """
  @type t :: %{optional(Entry.call_id()) => read()}
  @type read :: %{holder: Entry.call_id() | nil, background?: boolean()}

  @doc "A read that `holder` asked for, going by the calls of the Session."
  @spec read(%{optional(Entry.call_id()) => Call.t()}, Entry.call_id() | nil) :: read()
  def read(calls, holder) do
    background? = match?(%{^holder => %{mode: :background, outcome: nil}}, calls)
    %{holder: holder, background?: background?}
  end

  @doc """
  What is left once that entry is written. An entry says nothing about a read that
  was asked for after it.
  """
  @spec written(t(), Entry.t()) :: t()
  def written(reads, %Entry{type: :call_deferred, position: at, data: %{call_id: id}}) do
    Map.new(reads, fn
      {key, %{holder: ^id} = read} when key < at -> {key, %{read | background?: true}}
      other -> other
    end)
  end

  def written(reads, %Entry{type: :call_finished, position: at, data: %{call_id: id}}),
    do: Map.reject(reads, &match?({key, %{holder: ^id, background?: true}} when key < at, &1))

  def written(reads, %Entry{type: :run_finished, position: at}),
    do: Map.filter(reads, fn {key, read} -> read.background? or key > at end)

  def written(reads, %Entry{}), do: reads
end
