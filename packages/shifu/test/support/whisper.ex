defmodule Shifu.Whisper do
  @moduledoc "An exception with a field that its message doesn't show, and no log may."

  defexception [:seen]

  @impl Exception
  def message(_error), do: "it broke"
end
