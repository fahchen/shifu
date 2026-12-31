defmodule Shifu.Toolbox do
  @moduledoc """
  Brings the tools of a test.

      {Shifu.Toolbox, tools: %{"search" => [run: fn _args, _context -> {:ok, []} end]}}

  The options of a tool are the fields of `Shifu.Tool`. A model may ask for any of
  them, with any arguments, except for `"model"` itself.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_thread, opts), do: %{tools: Enum.map(opts[:tools], &tool/1)}

  defp tool({name, fields}) do
    defaults = [name: name, input_schema: %{}, output_schema: %{}, internal: name == "model"]
    struct!(Shifu.Tool, Keyword.merge(defaults, fields))
  end
end
