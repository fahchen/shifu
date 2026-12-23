defmodule Shifu do
  @moduledoc """
  Event-sourced agent runtime.

  Every fact about a Session is an entry on its Tape, and the Session is what
  you get by applying those entries in order. Three layers build on that:

    * the kernel writes entries, runs calls and recovers them after a crash
    * a loop plugin decides when to ask the model and when a Run is over
    * the application adds pausing, approval and the like

  The modules here are the contracts those layers share: `Shifu.Entry`,
  `Shifu.Session`, `Shifu.Plugin`, `Shifu.Executor` and `Shifu.Tape`.
  """

  @typedoc """
  The registered name of the process that owns a Session.

  It is a name and not a pid, because the process may restart while the
  processes that talk to it live on.
  """
  @type agent :: GenServer.name()
end
