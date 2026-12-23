defmodule Shifu.Kernel.Subscribers do
  @moduledoc """
  The processes that follow a Session.

  Each gets every entry from the position it asked for, once and in order. What
  is not an entry is sent to whoever is there, and never again.
  """

  alias Shifu.Entry

  @enforce_keys [:session_id]
  defstruct [:session_id, next: %{}, monitors: %{}]

  @type t :: %__MODULE__{
          session_id: String.t(),
          next: %{optional(pid()) => Entry.position()},
          monitors: %{optional(pid()) => reference()}
        }

  @doc "Nobody follows the Session yet."
  @spec new(String.t()) :: t()
  def new(session_id), do: %__MODULE__{session_id: session_id}

  @doc "Adds a process that wants entries from position `from` on. Adding it again moves it."
  @spec add(t(), pid(), Entry.position()) :: t()
  def add(%__MODULE__{} = subscribers, pid, from) do
    monitors = Map.put_new_lazy(subscribers.monitors, pid, fn -> Process.monitor(pid) end)
    %{subscribers | next: Map.put(subscribers.next, pid, from), monitors: monitors}
  end

  @doc "Whether the process follows the Session."
  @spec member?(t(), pid()) :: boolean()
  def member?(%__MODULE__{next: next}, pid), do: is_map_key(next, pid)

  @doc "Forgets a process that is gone."
  @spec remove(t(), pid()) :: t()
  def remove(%__MODULE__{} = subscribers, pid) do
    %{
      subscribers
      | next: Map.delete(subscribers.next, pid),
        monitors: Map.delete(subscribers.monitors, pid)
    }
  end

  @doc """
  The first position somebody still has to get, if it is up to `position`.
  """
  @spec behind(t(), non_neg_integer()) :: Entry.position() | nil
  def behind(%__MODULE__{next: next}, position) do
    first = next |> Map.values() |> Enum.min(fn -> position + 1 end)
    if first <= position, do: first
  end

  @doc "Sends entries to everybody who doesn't have them yet."
  @spec send_entries(t(), [Entry.t()]) :: t()
  def send_entries(%__MODULE__{} = subscribers, entries) do
    next =
      Map.new(subscribers.next, fn {pid, next} ->
        {pid, Enum.reduce(entries, next, &send_entry(subscribers, pid, &1, &2))}
      end)

    %{subscribers | next: next}
  end

  @doc "Sends something that is not on the Tape."
  @spec send_notice(t(), term()) :: :ok
  def send_notice(%__MODULE__{} = subscribers, notice) do
    Enum.each(subscribers.next, fn {pid, _next} ->
      send(pid, {:shifu, subscribers.session_id, {:notice, notice}})
    end)
  end

  defp send_entry(subscribers, pid, %Entry{position: position} = entry, next)
       when position >= next do
    send(pid, {:shifu, subscribers.session_id, {:entry, entry}})
    position + 1
  end

  defp send_entry(_subscribers, _pid, _entry, next), do: next
end
