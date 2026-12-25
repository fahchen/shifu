defmodule Shifu.Examples.Redactor do
  @moduledoc """
  Takes secrets out of results, and out of what other plugins add, before that is
  written. Notes how many there were.

  It belongs behind plugins that change entries: it doesn't see what one after it
  puts in. What they add comes by wherever it stands.

  The option `:secrets` says how to get them, as `{module, function, args}`. The
  plugin doesn't keep them: its state is stored with every snapshot.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_agent, opts), do: %{private: %{secrets: opts[:secrets]}}

  @impl Shifu.Plugin
  def prepare_entry(_session, %{data: %{by: __MODULE__}} = entry), do: entry

  def prepare_entry(session, %{type: :call_finished} = entry),
    do: redact(session, entry, :value)

  def prepare_entry(session, %{type: :custom} = entry), do: redact(session, entry, :data)
  def prepare_entry(_session, entry), do: entry

  defp redact(session, entry, key) do
    {module, function, args} = session.private.secrets
    secrets = apply(module, function, args)

    case replace(entry.data[key], secrets, 0) do
      {_same, 0} ->
        entry

      {clean, count} ->
        {%{entry | data: %{entry.data | key => clean}}, [custom("redacted", %{count: count})]}
    end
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
