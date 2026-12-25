defmodule Shifu.PluginCrash do
  @moduledoc """
  What the application is told when a plugin breaks.

    * `plugin` and `callback` - where it happened
    * `reason` - the exception, or what was wrong with the answer
    * `stacktrace` - without arguments, and empty if the callback returned, but
      with a wrong answer
  """

  @enforce_keys [:plugin, :callback, :reason]
  defstruct [:plugin, :callback, :reason, stacktrace: []]

  @type t :: %__MODULE__{
          plugin: module(),
          callback: atom(),
          reason: term(),
          stacktrace: Exception.stacktrace()
        }
end
