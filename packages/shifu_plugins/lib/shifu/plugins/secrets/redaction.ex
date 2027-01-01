defmodule Shifu.Plugins.Secrets.Redaction do
  @moduledoc false
  # Puts `[secret:name]` where a value of that name is, in whatever a term is made
  # of. What isn't found is in the moduledoc of `Shifu.Plugins.Secrets`.

  @typep patterns :: [{String.t(), name :: String.t()}]

  @doc "`term` without the values, each under its name."
  @spec redact(term(), [{name :: String.t(), value :: binary()}]) :: term()
  def redact(term, []), do: term
  def redact(term, secrets), do: walk(term, patterns(secrets))

  # A value, and how it looks once it is printed, encoded as JSON or put into a URL.
  defp patterns(secrets) do
    for {name, value} <- secrets,
        form <-
          Enum.uniq([
            value,
            printed(value),
            URI.encode(value),
            URI.encode_www_form(value) | json(value)
          ]),
        do: {form, name}
  end

  defp printed(value) do
    case inspect(value, limit: :infinity, printable_limit: :infinity) do
      <<?", quoted::binary>> -> binary_part(quoted, 0, byte_size(quoted) - 1)
      bytes -> bytes
    end
  end

  defp json(value) do
    if String.valid?(value),
      do: [value |> JSON.encode!() |> String.slice(1..-2//1)],
      else: []
  end

  defp walk(text, patterns) when is_binary(text), do: replace(text, patterns)
  # The tail as well, which may be anything.
  defp walk([head | tail], patterns), do: [walk(head, patterns) | walk(tail, patterns)]

  defp walk(tuple, patterns) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> walk(patterns) |> List.to_tuple()

  # The fields keep their names, or it wouldn't be one any more.
  defp walk(%module{} = struct, patterns) do
    fields = Map.from_struct(struct)
    clean = Map.new(fields, fn {key, value} -> {key, walk(value, patterns)} end)
    Map.put(clean, :__struct__, module)
  end

  defp walk(map, patterns) when is_map(map),
    do: Map.new(map, fn {key, value} -> {walk(key, patterns), walk(value, patterns)} end)

  defp walk(other, _patterns), do: other

  # All places are looked for in the text as it was, so that nothing is left of two
  # that overlap, and nothing is found inside a placeholder.
  @spec replace(binary(), patterns()) :: binary()
  defp replace(text, patterns) do
    found =
      for {form, name} <- patterns, {start, length} <- places(text, form, 0) do
        {start, -length, name}
      end

    case Enum.sort(found) do
      [] -> text
      sorted -> sorted |> merge() |> cut(text, 0)
    end
  end

  defp places(text, form, from) do
    case :binary.match(text, form, scope: {from, byte_size(text) - from}) do
      {start, length} -> [{start, length} | places(text, form, start + 1)]
      :nomatch -> []
    end
  end

  # What overlaps is one place, with the name of the longest in it.
  defp merge([{start, negative, name} | later]),
    do: merge(later, {start, start - negative, -negative, name})

  defp merge([], {start, stop, _longest, name}), do: [{start, stop, name}]

  defp merge([{start, negative, name} | later], {from, stop, longest, chosen})
       when start < stop do
    {longest, chosen} =
      if -negative > longest, do: {-negative, name}, else: {longest, chosen}

    merge(later, {from, max(stop, start - negative), longest, chosen})
  end

  defp merge(later, {start, stop, _longest, name}), do: [{start, stop, name} | merge(later)]

  defp cut([], text, done), do: binary_part(text, done, byte_size(text) - done)

  defp cut([{start, stop, name} | later], text, done) do
    before = binary_part(text, done, start - done)
    before <> "[secret:#{name}]" <> cut(later, text, stop)
  end
end
