defmodule Shifu.Plugins.Model.SSE do
  @moduledoc """
  Reads server-sent events, the format in which services stream an answer.

  Only the data of an event is returned. Comments, which servers send to keep a
  connection open, and other fields are skipped.
  """

  use TypedStructor

  typed_structor do
    @typedoc "What has come in of an event that isn't complete."

    field :rest, binary(), default: ""
    field :data, [String.t()], default: []
  end

  @doc "The data of the events that are complete with this piece."
  @spec parse(t(), binary()) :: {[String.t()], t()}
  def parse(%__MODULE__{} = state, piece) do
    [rest | lines] = Enum.reverse(String.split(state.rest <> piece, "\n"))

    {events, data} =
      lines
      |> Enum.reverse()
      |> Enum.reduce({[], state.data}, &line(String.trim_trailing(&1, "\r"), &2))

    {Enum.reverse(events), %{state | rest: rest, data: data}}
  end

  # An empty line ends an event.
  defp line("", {events, []}), do: {events, []}

  defp line("", {events, data}) do
    event = data |> Enum.reverse() |> Enum.join("\n")
    {[event | events], []}
  end

  defp line("data: " <> value, {events, data}), do: {events, [value | data]}
  defp line("data:" <> value, {events, data}), do: {events, [value | data]}
  defp line(_other, state), do: state
end
