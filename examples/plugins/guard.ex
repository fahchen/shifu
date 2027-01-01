defmodule Shifu.Examples.Guard do
  @moduledoc """
  Keeps results with a secret from everybody.

  `Shifu.Examples.Redactor` rewrites the value instead, which is better where the
  rest of it is needed. An answer of the model that must not be used has to be
  denied as a whole.
  """

  use Shifu.Plugin, on_crash: :fail_run

  @impl Shifu.Plugin
  def check_entry(_session, %{type: :call_finished, data: data}), do: check(data.value)
  def check_entry(_session, %{type: :assigns_changed, data: data}), do: check(data.assigns)

  # All of it: by default the end of a long text is left out.
  defp check(term) do
    if inspect(term, limit: :infinity, printable_limit: :infinity) =~ "secret",
      do: {:deny, "it has a password in it"},
      else: :ok
  end
end
