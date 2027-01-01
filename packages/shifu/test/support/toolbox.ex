defmodule Shifu.Toolbox do
  @moduledoc """
  Brings the tools of a test.

      {Shifu.Toolbox, tools: %{"search" => [run: fn _args, _context -> {:ok, []} end]}}

  The options of a tool are the fields of `Shifu.Tool`. A model may ask for any of
  them, with any arguments, except for `"model"` itself. That is tried as often as the one
  of `Shifu.Plugins.Model`, but without a wait.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_thread, opts), do: %{tools: Enum.map(opts[:tools], &tool/1)}

  defp tool({name, fields}) do
    defaults = [name: name, input_schema: %{}, output_schema: %{}] ++ defaults(name)
    struct!(Shifu.Tool, Keyword.merge(defaults, fields))
  end

  defp defaults("model"), do: [internal: true, max_retries: 3, retry_delay: 0, resend: true]
  defp defaults(_name), do: []
end
