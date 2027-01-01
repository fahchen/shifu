defmodule Shifu.ModelCase do
  @moduledoc "What tests of a Session with a model need."

  import Shifu.SessionCase, only: [entries: 1]

  @doc "Whether the main line has ended its last Run because the request to the model failed."
  @spec model_failed?(map()) :: boolean()
  def model_failed?(context) do
    match?(
      %{type: :run_finished, data: %{status: :failed, reason: {:model_failed, _why}}},
      context |> entries() |> Enum.filter(&(&1.line == "main")) |> List.last()
    )
  end
end
