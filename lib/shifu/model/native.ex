defmodule Shifu.Model.Native do
  @moduledoc """
  What a service sent, item by item, next to the answer that was made of it.

  Some services want more back than a text and tools: what the model thought, signed
  or encrypted, belongs to the conversation as well. A provider keeps that under
  `:native` of the answer and sends it back in later requests.

  It says the same as the answer once more, and what is encrypted may say anything.
  So it is only good for the very answer it came with. If a plugin changes the `:text`,
  the `:tools` or the `:reasoning` of an answer, or anything in here, all of it goes:
  `Shifu.Model` takes it out before the answer is written, and `items/2` no longer
  returns it. The service then gets the text and the tools as the plugin left them,
  and the model goes on without what it thought for this answer.

  A provider of another service can use this, too.
  """

  alias Shifu.DefaultLoop

  @doc """
  Adds the items of a service to a complete answer.

  `format` says whose they are. Another service can't read them.
  """
  @spec put(DefaultLoop.answer(), format :: atom(), items :: [map()]) :: DefaultLoop.answer()
  def put(answer, format, items) do
    native = %{format: format, items: items}
    Map.put(answer, :native, Map.put(native, :made_with, fingerprint(answer, native)))
  end

  @doc "The items to send back, or `nil` if there are none of this format that still hold."
  @spec items(DefaultLoop.answer(), format :: atom()) :: [map()] | nil
  def items(%{native: %{format: format, items: items}} = answer, format),
    do: if(intact?(answer), do: items)

  def items(_answer, _format), do: nil

  @doc "Whether nobody has changed the answer since `put/3`. One without items is, too."
  @spec intact?(term()) :: boolean()
  def intact?(%{native: %{made_with: made_with} = native} = answer),
    do: made_with == fingerprint(answer, Map.delete(native, :made_with))

  def intact?(answer), do: not (is_map(answer) and is_map_key(answer, :native))

  # Whoever edits an answer isn't trying to go unnoticed, so any hash will do.
  defp fingerprint(answer, native) do
    said = {answer[:text], answer[:tools], answer[:reasoning]}
    {said, native} |> :erlang.term_to_binary([:deterministic]) |> :erlang.md5() |> Base.encode16()
  end
end
