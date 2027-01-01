defmodule Shifu.Plugins.SecretsChangeTest do
  @moduledoc "`Shifu.Plugins.Secrets` while the list of plugins changes."

  use Shifu.SessionCase, async: true

  import Shifu.Listed

  alias Shifu.Held
  alias Shifu.Plugins.Secrets
  alias Shifu.Toolbox

  defmodule Needs do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, _opts), do: %{required_tools: ["read_secret"]}
  end

  defp running(context, plugins) do
    {:ok, session} = open(context, plugins: plugins)
    session
  end

  defp changed(context, result) do
    assert result == :ok
    _state = rest(context)
    await(fn -> Shifu.Listed.caught_up?(Shifu.thread(context.id)) end)
    :ok
  end

  defp toolbox(tools, as \\ nil), do: {Toolbox, [tools: tools] ++ if(as, do: [as: as], else: [])}

  describe "Shifu.Plugins.Secrets" do
    defp secrets(more \\ []) do
      {Secrets, [secrets: %{"a" => {__MODULE__, :a}}] ++ more}
    end

    @behaviour Shifu.Plugins.Secrets.Source
    @impl Shifu.Plugins.Secrets.Source
    def fetch(:a), do: {:ok, "value-of-a"}
    def fetch(:b), do: {:ok, "value-of-b"}

    defp reads(context, more \\ []) do
      test = self()

      use_it = fn _args, tool ->
        {:ok, value} = Secrets.fetch(tool, Secrets.secret("a"))
        send(test, {:read, self()})
        receive(do: (:go_on -> {:ok, value}))
      end

      tools = %{"use" => [run: use_it]}
      session = running(context, [secrets() | more] ++ [Held.name(toolbox(tools))])
      :ok = push_and_wait(session, {:call, "use", %{}}, id: "1")
      assert_receive {:read, tool}
      {session, tool}
    end

    test "keeps what was read through a change of its options", context do
      {session, tool} = reads(context)
      more = %{"a" => {__MODULE__, :a}, "b" => {__MODULE__, :b}}
      changed(context, Shifu.update_plugin(session, Secrets, secrets: more))
      send(tool, :go_on)

      await(fn -> Enum.count(types(context), &(&1 == :call_finished)) == 2 end)
      refute inspect(entries(context)) =~ "value-of-a"
    end

    test "still takes out what was read before it was turned off, and nothing read after",
         context do
      {session, tool} = reads(context)

      changed(
        context,
        Shifu.update_plugin(session, Secrets, secrets() |> elem(1) |> Keyword.put(:redact, false))
      )

      send(tool, :go_on)
      await(fn -> Enum.count(types(context), &(&1 == :call_finished)) == 2 end)
      refute inspect(entries(context)) =~ "value-of-a"

      await_idle(context)
      :ok = push_and_wait(session, {:call, "use", %{}}, id: "2")
      assert_receive {:read, tool}
      send(tool, :go_on)
      await(fn -> Enum.count(types(context), &(&1 == :call_finished)) == 4 end)
      assert inspect(entries(context)) =~ "value-of-a"
    end

    test "can't be taken out while a plugin needs it", context do
      session = running(context, [secrets(), Needs])

      assert Shifu.remove_plugin(session, Secrets) ==
               {:error, {:missing_tool, "read_secret", Needs}}
    end
  end
end
