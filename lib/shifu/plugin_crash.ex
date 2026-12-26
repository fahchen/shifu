defmodule Shifu.PluginCrash do
  @moduledoc """
  What the application is told when a plugin breaks.

    * `plugin` and `callback` - where it happened, see `t:Shifu.Plugin.id/0`
    * `reason` - the exception, or what was wrong with the answer
    * `stacktrace` - without arguments, and empty if the callback returned, but
      with a wrong answer
  """

  use TypedStructor

  typed_structor do
    field :plugin, Shifu.Plugin.id(), enforce: true
    field :callback, atom(), enforce: true
    field :reason, term(), enforce: true
    field :stacktrace, Exception.stacktrace(), default: []
  end
end
