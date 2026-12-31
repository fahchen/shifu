defmodule Shifu.Kernel.Subscribers do
  @moduledoc """
  The processes that follow a Session.

  Each gets the entries of a line after the last one it has, once and in order. What
  is not an entry is sent to whoever is there, and never again.
  """

  use TypedStructor

  alias Shifu.Entry

  typed_structor do
    field :session_id, String.t(), enforce: true
    field :seen, %{optional(pid()) => seen()}, default: %{}
    field :monitors, %{optional(pid()) => reference()}, default: %{}
  end

  @typedoc "The last number of each line that somebody has. A line that isn't there is new."
  @type seen :: %{optional(Entry.line()) => non_neg_integer()}

  @doc "Nobody follows the Session yet."
  @spec new(String.t()) :: t()
  def new(session_id), do: %__MODULE__{session_id: session_id}

  @doc "Adds a process that has the entries up to those in `seen`. Adding it again moves it."
  @spec add(t(), pid(), seen()) :: t()
  def add(%__MODULE__{} = subscribers, pid, seen) do
    monitors = Map.put_new_lazy(subscribers.monitors, pid, fn -> Process.monitor(pid) end)
    %{subscribers | seen: Map.put(subscribers.seen, pid, seen), monitors: monitors}
  end

  @doc "Forgets a process that is gone."
  @spec remove(t(), pid()) :: t()
  def remove(%__MODULE__{} = subscribers, pid) do
    %{
      subscribers
      | seen: Map.delete(subscribers.seen, pid),
        monitors: Map.delete(subscribers.monitors, pid)
    }
  end

  @doc """
  What everybody has, if somebody lacks an entry of a Tape whose lines end at `last`.
  """
  @spec behind(t(), %{optional(Entry.line()) => Entry.line_number()}) :: seen() | nil
  def behind(%__MODULE__{seen: seen}, last) do
    everybody = Map.values(seen)

    had =
      Map.new(last, fn {line, number} ->
        {line, everybody |> Enum.map(&Map.get(&1, line, 0)) |> Enum.min(fn -> number end)}
      end)

    if Enum.any?(last, fn {line, number} -> had[line] < number end), do: had
  end

  @doc "Sends entries to everybody who doesn't have them yet."
  @spec send_entries(t(), [Entry.t()]) :: t()
  def send_entries(%__MODULE__{} = subscribers, entries) do
    seen =
      Map.new(subscribers.seen, fn {pid, seen} ->
        {pid, Enum.reduce(entries, seen, &send_entry(subscribers, pid, &1, &2))}
      end)

    %{subscribers | seen: seen}
  end

  @doc "Sends something that is not on the Tape."
  @spec send_notice(t(), term()) :: :ok
  def send_notice(%__MODULE__{} = subscribers, notice) do
    Enum.each(subscribers.seen, fn {pid, _seen} ->
      send(pid, {:shifu, subscribers.session_id, {:notice, notice}})
    end)
  end

  @doc "As `send_notice/2`, for a notice of a fork."
  @spec send_fork_notice(t(), String.t(), term()) :: :ok
  def send_fork_notice(%__MODULE__{} = subscribers, name, notice) do
    Enum.each(subscribers.seen, fn {pid, _seen} ->
      send(pid, {:shifu, subscribers.session_id, {:fork, name, notice}})
    end)
  end

  defp send_entry(subscribers, pid, %Entry{line: line, number: number} = entry, seen) do
    if number > Map.get(seen, line, 0) do
      send(pid, {:shifu, subscribers.session_id, {:entry, entry}})
      Map.put(seen, line, number)
    else
      seen
    end
  end
end
