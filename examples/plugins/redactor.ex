defmodule Shifu.Examples.Redactor do
  @moduledoc """
  Takes secrets out of inputs and results, out of what other plugins add, and out of
  the metadata of every entry, before that is written.

  It belongs in front. There it cleans an entry before other plugins get to see it,
  and once more after all of them have changed it. Nobody has the word after that.

  It notes how many secrets it found at first. What other plugins put in later is
  taken out without a note, because nothing can be added by then.

  The arguments of a call stay as they are, or the tool would run with something
  else. A secret doesn't belong there: the tool has to get it by itself.

  No plugin is asked about a stop of the application, nor about the start and the end of a
  Run. So a secret in the metadata of `Shifu.stop/4` is written. IDs, names and the
  reason of an end can't be changed either.

  The option `:secrets` says how to get them, as `{module, function, args}`. The
  plugin doesn't keep them: its state is stored with every snapshot.
  """

  use Shifu.Plugin, on_crash: :fail_run

  @schema NimbleOptions.new!(secrets: [type: :mfa, required: true, redact: true])

  @impl Shifu.Plugin
  def init(_thread, opts),
    do: %{private: %{secrets: NimbleOptions.validate!(opts, @schema)[:secrets]}}

  @impl Shifu.Plugin
  def prepare_entry(session, entry) do
    case redact(session, entry) do
      {entry, 0} -> entry
      {entry, count} -> {entry, [custom("redacted", %{count: count})]}
    end
  end

  @impl Shifu.Plugin
  def revise_entry(session, entry), do: session |> redact(entry) |> elem(0)

  defp redact(session, entry) do
    {module, function, args} = session.private.secrets

    {clean, count} =
      entry.data |> Map.take(keys(entry)) |> replace(apply(module, function, args), 0)

    {%{entry | data: Map.merge(entry.data, clean)}, count}
  end

  defp keys(%{type: :input_received}), do: [:content, :meta]
  defp keys(%{type: :call_finished}), do: [:value, :meta]
  defp keys(%{type: :custom_recorded}), do: [:data, :meta]
  defp keys(%{type: :assigns_changed}), do: [:assigns, :meta]
  defp keys(_entry), do: [:meta]

  defp replace(term, [], count), do: {term, count}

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

  defp replace(%module{} = struct, secrets, count) do
    {fields, count} = struct |> Map.from_struct() |> replace(secrets, count)
    {Map.put(fields, :__struct__, module), count}
  end

  defp replace(map, secrets, count) when is_map(map) do
    {pairs, count} = map |> Map.to_list() |> replace(secrets, count)
    {Map.new(pairs), count}
  end

  defp replace(other, _secrets, count), do: {other, count}
end
