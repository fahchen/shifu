defmodule Shifu.Examples.Redactor do
  @moduledoc """
  Takes secrets out of inputs and results, and out of what other plugins add,
  before that is written.

  It belongs in front. There it cleans an entry before other plugins get to see it,
  and once more after all of them have changed it. Nobody has the word after that.

  It notes how many secrets it found at first. What other plugins put in later is
  taken out without a note, because nothing can be added by then.

  The arguments of a call stay as they are, or the tool would run with something
  else. A secret doesn't belong there: the tool has to get it by itself.

  The option `:secrets` says how to get them, as `{module, function, args}`. The
  plugin doesn't keep them: its state is stored with every snapshot.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_agent, opts), do: %{private: %{secrets: opts[:secrets]}}

  @impl Shifu.Plugin
  def prepare_entry(session, entry) do
    case redact(session, entry) do
      {entry, 0} -> entry
      {entry, count} -> {entry, [custom("redacted", %{count: count})]}
    end
  end

  @impl Shifu.Plugin
  def revise_entry(session, entry), do: session |> redact(entry) |> elem(0)

  defp redact(session, %{type: :input_received} = entry), do: redact(session, entry, :content)
  defp redact(session, %{type: :call_finished} = entry), do: redact(session, entry, :value)
  defp redact(session, %{type: :custom} = entry), do: redact(session, entry, :data)
  defp redact(session, %{type: :assigned} = entry), do: redact(session, entry, :assigns)
  defp redact(_session, entry), do: {entry, 0}

  defp redact(session, entry, key) do
    {module, function, args} = session.private.secrets
    {clean, count} = replace(entry.data[key], apply(module, function, args), 0)
    {%{entry | data: %{entry.data | key => clean}}, count}
  end

  defp replace(text, secrets, count) when is_binary(text) do
    found = text |> :binary.matches(secrets) |> length()
    {String.replace(text, secrets, "***"), count + found}
  end

  defp replace(list, secrets, count) when is_list(list),
    do: Enum.map_reduce(list, count, &replace(&1, secrets, &2))

  defp replace(tuple, secrets, count) when is_tuple(tuple) do
    {list, count} = tuple |> Tuple.to_list() |> replace(secrets, count)
    {List.to_tuple(list), count}
  end

  defp replace(map, secrets, count) when is_map(map) and not is_struct(map) do
    {pairs, count} = map |> Map.to_list() |> replace(secrets, count)
    {Map.new(pairs), count}
  end

  defp replace(other, _secrets, count), do: {other, count}
end
