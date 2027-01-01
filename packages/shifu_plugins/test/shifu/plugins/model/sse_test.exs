defmodule Shifu.Plugins.Model.SSETest do
  use ExUnit.Case, async: true

  alias Shifu.Plugins.Model.SSE

  @stream ": ping\n\ndata: {\"a\":1}\n\nevent: x\r\nid: 7\r\ndata:two\r\ndata: lines, é\r\n\r\n\n\ndata: [DONE]\n\n"
  @events [~s({"a":1}), "two\nlines, é", "[DONE]"]

  test "returns the data of each event" do
    assert {@events, %SSE{rest: "", data: []}} = SSE.parse(%SSE{}, @stream)
  end

  test "doesn't mind where the stream is cut into pieces" do
    for size <- 1..byte_size(@stream) do
      assert {@events, %SSE{rest: "", data: []}} = @stream |> pieces(size) |> parse_all()
    end
  end

  test "keeps an event that isn't complete" do
    assert {[], state} = SSE.parse(%SSE{}, "data: 1\ndata: 2")
    assert {["1\n2"], _state} = SSE.parse(state, "\n\n")
  end

  defp parse_all(pieces) do
    Enum.reduce(pieces, {[], %SSE{}}, fn piece, {events, state} ->
      {more, state} = SSE.parse(state, piece)
      {events ++ more, state}
    end)
  end

  defp pieces(binary, size) when byte_size(binary) <= size, do: [binary]

  defp pieces(binary, size) do
    <<piece::binary-size(^size), rest::binary>> = binary
    [piece | pieces(rest, size)]
  end
end
