defmodule Shifu.Examples.Redactor do
  @moduledoc """
  Takes secrets out of results before they are written, and notes how many.

  The option `:secrets` says how to get them, as `{module, function, args}`. The
  plugin doesn't keep them: its state is stored with every snapshot.
  """

  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_agent, opts), do: %{private: %{secrets: opts[:secrets]}}

  @impl Shifu.Plugin
  def prepare_entry(session, %{type: :call_finished, data: %{value: text} = data} = entry)
      when is_binary(text) do
    {module, function, args} = session.private.secrets
    secrets = apply(module, function, args)

    case text |> :binary.matches(secrets) |> length() do
      0 ->
        entry

      count ->
        value = String.replace(text, secrets, "[secret]")
        {%{entry | data: %{data | value: value}}, [custom("redacted", %{count: count})]}
    end
  end

  def prepare_entry(_session, entry), do: entry
end
