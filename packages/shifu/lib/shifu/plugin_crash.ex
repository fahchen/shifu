defmodule Shifu.PluginCrash do
  @moduledoc """
  What the application is told when a plugin breaks.

    * `plugin` and `callback` - where it happened, see `t:Shifu.Plugin.id/0`. The callback is
      `nil` if it was the process that Shifu runs the plugin's code from.
    * `about` - the type of the entry it was asked about, and for a call its tool. `nil` for
      `init` and `propose`.
    * `reason` - the exception, or `:invalid_answer` if the callback returned what it may not.
      What that was isn't in here, as it may hold anything.
    * `stacktrace` - without arguments, and empty if the callback returned, but
      with a wrong answer
  """

  use TypedStructor

  @typedoc "What a callback was asked about."
  @type about :: Shifu.Entry.type() | {Shifu.Entry.type(), tool :: String.t()} | nil

  typed_structor do
    field :plugin, Shifu.Plugin.id(), enforce: true
    field :callback, atom(), enforce: true
    field :about, about()
    field :reason, term(), enforce: true
    field :stacktrace, Exception.stacktrace(), default: []
  end
end
