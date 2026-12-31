defmodule Shifu.Scripted do
  @moduledoc """
  Plugins for tests that do what the functions in their options say.

  `use Shifu.Scripted, only: callbacks` defines a plugin module with those
  callbacks. Each looks for a function under its own name in the options and
  otherwise changes nothing.
  """

  @callbacks [:propose, :prepare_entry, :revise_entry, :check_entry, :apply_entry]

  defmacro __using__(opts) do
    only = Keyword.get(opts, :only, @callbacks)

    [
      quote do
        # As the kernel does without it, but nobody has to be warned.
        use Shifu.Plugin, on_crash: :skip

        def init(thread, opts) do
          init = Keyword.get(opts, :init, fn _thread -> %{} end)
          Map.merge(%{private: %{script: opts}}, init.(thread))
        end

        defp script(session, callback, default),
          do: Keyword.get(session.private.script, callback, default)
      end
      | Enum.map(only, &callback/1)
    ]
  end

  defp callback(:propose) do
    quote do
      def propose(session), do: script(session, :propose, fn _session -> :pass end).(session)
    end
  end

  defp callback(:prepare_entry) do
    quote do
      def prepare_entry(session, entry),
        do: script(session, :prepare_entry, fn _session, entry -> entry end).(session, entry)
    end
  end

  defp callback(:revise_entry) do
    quote do
      def revise_entry(session, entry),
        do: script(session, :revise_entry, fn _session, entry -> entry end).(session, entry)
    end
  end

  defp callback(:check_entry) do
    quote do
      def check_entry(session, entry),
        do: script(session, :check_entry, fn _session, _entry -> :ok end).(session, entry)
    end
  end

  defp callback(:apply_entry) do
    quote do
      def apply_entry(session, entry),
        do: script(session, :apply_entry, fn session, _entry -> session end).(session, entry)
    end
  end
end
