defmodule Shifu.Plugins do
  @moduledoc """
  The plugins that come with Shifu, each an ordinary plugin that an application can replace:

    * `Shifu.Plugins.DefaultLoop` - decides when to ask the model
    * `Shifu.Plugins.Model` - asks it
    * `Shifu.Plugins.Files` - lets the model read, create and change files
    * `Shifu.Plugins.Bash` - lets it run commands, without a sandbox
    * `Shifu.Plugins.Forking` - lets it work in forks and go back
    * `Shifu.Plugins.Secrets` - names for keys and settings, and keeps keys off the Tape

  `default/1` puts together the first two with those of the application.
  """

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model
  alias Shifu.Plugins.Options

  @schema Options.schema!(plugins: [type: {:list, :any}, default: []])

  @loop [:model_params, :max_repeats]

  @doc """
  A list of plugins for `Shifu.start_session/1` that is ready to use: those of the
  application, then `Shifu.Plugins.Model`, then `Shifu.Plugins.DefaultLoop`.

      Shifu.Plugins.default(
        provider: {Shifu.Plugins.Model.OpenAI, base_url: "http://localhost:11434/v1"},
        model_params: %{model: "qwen2.5:1.5b"},
        plugins: [MyApp.Dice]
      )

  `:plugins` are those of the application, none by default. `:model_params` and `:max_repeats`
  go to the loop, and all others to `Shifu.Plugins.Model`, which refuses those it doesn't know.
  It is a plain list, so anything else can be done with it, or without this function.
  """
  @spec default(keyword()) :: [Shifu.Plugin.spec()]
  def default(opts) do
    {own, opts} = Keyword.split(opts, [:plugins])
    {loop, model} = Keyword.split(opts, @loop)
    Options.validate!(own, @schema)[:plugins] ++ [{Model, model}, {DefaultLoop, loop}]
  end
end
