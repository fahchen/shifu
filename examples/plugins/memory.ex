defmodule Shifu.Examples.Memory do
  @moduledoc """
  Puts what is known about the user below each input, so that the model sees it.

  The option `:recall` says where to look, as `{module, function, args}`. The
  function gets the text of the input before the other arguments, and returns a list
  of texts.

  What it finds may hold a secret. That is not up to this plugin, see
  `Shifu.Examples.Redactor`.
  """

  use Shifu.Plugin

  @schema NimbleOptions.new!(recall: [type: :mfa, required: true, redact: true])

  @impl Shifu.Plugin
  def init(_thread, opts),
    do: %{private: %{recall: NimbleOptions.validate!(opts, @schema)[:recall]}}

  @impl Shifu.Plugin
  def prepare_entry(session, %{type: :input_received, data: %{content: text} = data} = entry)
      when is_binary(text) do
    {module, function, args} = session.private.recall
    known = apply(module, function, [text | args])
    %{entry | data: %{data | content: Enum.join([text | known], "\n")}}
  end
end
