defmodule Shifu.StaysOpen do
  @moduledoc """
  Keeps every Run open until it is stopped, for tests that need one in which nothing
  happens. See `:run` of `Shifu.SessionCase.start/2`.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def propose(%{run: nil}), do: :pass
  def propose(_session), do: {:wait, :stop}
end
