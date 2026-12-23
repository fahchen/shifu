defmodule Shifu.Scripted do
  @moduledoc """
  Plugins for tests that do what the functions in their options say.

  `use Shifu.Scripted, only: callbacks` defines a plugin module with those
  callbacks. Each looks for a function under its own name in the options and
  otherwise does what a plugin does by default.
  """

  @callbacks [:next_step, :before_append, :apply_entry]

  defmacro __using__(opts) do
    only = Keyword.get(opts, :only, @callbacks)

    [
      quote do
        use Shifu.Plugin

        def init_session(session, opts), do: put_private(session, :script, opts)

        defp script(session, callback, default),
          do: Keyword.get(session.private.script, callback, default)
      end
      | Enum.map(only, &callback/1)
    ]
  end

  defp callback(:next_step) do
    quote do
      def next_step(session), do: script(session, :next_step, fn _session -> :pass end).(session)
    end
  end

  defp callback(:before_append) do
    quote do
      def before_append(session, entry),
        do:
          script(session, :before_append, fn _session, entry -> {:ok, entry} end).(session, entry)
    end
  end

  defp callback(:apply_entry) do
    quote do
      def apply_entry(session, entry),
        do: script(session, :apply_entry, fn session, _entry -> session end).(session, entry)
    end
  end
end
