defmodule Shifu.Plugins.Secrets.Scope do
  @moduledoc false
  # For how long what a read got is taken out of entries.
  #
  # The plugin keeps the reads on the Session, to know which count without asking
  # anybody. The process that has their values keeps them the same way, to drop
  # those that don't count any more. Both go by these rules.
  #
  # A value counts until the line is idle, unless the call that asked for it is in the
  # background: then it counts until that one has its outcome. That a line is idle isn't
  # on the Tape. The process hears of it as it happens, and the plugin sees at the next
  # Run that it was.

  alias Shifu.Entry
  alias Shifu.Session.Call

  @typedoc """
  By the call ID of the read: the call that asked for it, if a call did, and whether that
  one is in the background.
  """
  @type t :: %{optional(Entry.call_id()) => read()}
  @type read :: %{holder: Entry.call_id() | nil, background?: boolean()}

  @doc "A read that `holder` asked for, going by the calls of the Session."
  @spec read(%{optional(Entry.call_id()) => Call.t()}, Entry.call_id() | nil) :: read()
  def read(calls, holder) do
    background? = match?(%{^holder => %{mode: :background, outcome: nil}}, calls)
    %{holder: holder, background?: background?}
  end

  @doc "What is left of reads that were asked for before that entry, once it is written."
  @spec written(t(), Entry.t()) :: t()
  def written(reads, %Entry{type: type, data: %{call_id: id}})
      when type in [:call_deferred, :call_awaited] do
    Map.new(reads, fn
      {key, %{holder: ^id} = read} -> {key, %{read | background?: type == :call_deferred}}
      other -> other
    end)
  end

  def written(reads, %Entry{type: :call_finished, data: %{call_id: id}}),
    do: Map.reject(reads, &match?({_key, %{holder: ^id, background?: true}}, &1))

  def written(reads, %Entry{type: :run_started, data: %{fresh: true}}), do: idle(reads)
  def written(reads, %Entry{}), do: reads

  @doc "What is left of the reads of a line once it is idle."
  @spec idle(t()) :: t()
  def idle(reads), do: Map.filter(reads, fn {_key, read} -> read.background? end)
end
