defmodule Shifu.PluginListTest do
  @moduledoc "The list of plugins on the Tape: how a Session is opened with it."

  use Shifu.SessionCase, async: true

  import Shifu.Listed

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Listed.Counter
  alias Shifu.Tape
  alias Shifu.Toolbox

  # Would break if asked about the list, and counts the lists it sees.
  defmodule Sees do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def prepare_entry(_session, entry), do: refuse(entry, entry)

    @impl Shifu.Plugin
    def revise_entry(_session, entry), do: refuse(entry, entry)

    @impl Shifu.Plugin
    def check_entry(_session, entry), do: refuse(entry, :ok)

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :configured, data: data}),
      do: Shifu.Plugin.assign(session, :listed, length(data.plugins))

    def apply_entry(session, _entry), do: session

    defp refuse(%{type: :configured}, _answer), do: raise("asked about the list")
    defp refuse(_entry, answer), do: answer
  end

  defmodule Step do
    use Shifu.Scripted
  end

  def run(args, _context), do: {:ok, args}

  describe "the first start" do
    test "writes the list, which no plugin is asked about and each sees", context do
      tools = %{"lint" => [run: &__MODULE__.run/2]}
      branches = %{"research" => [plugins: [Counter]]}
      plugins = [Sees, {Counter, step: 2}, {Toolbox, tools: tools}]

      {:ok, agent} =
        open(context, plugins: plugins, tools: %{"lint" => Toolbox}, branches: branches)

      :ok = send_and_wait(agent, "m1", "hi")
      assert {:ok, [first, input]} = Tape.read(context.tape)
      assert %Entry{position: 1, type: :configured, version: 2, data: data} = first
      assert %Entry{position: 2, type: :input_received} = input

      list = [{Sees, []}, {Counter, step: 2}, {Toolbox, tools: tools}]

      given = %{
        plugins: list,
        tools: %{"lint" => Toolbox},
        branches: %{"research" => [plugins: [{Counter, []}]]}
      }

      assert data == Map.merge(given, %{given: given, meta: %{}})
      assert Shifu.status(agent).assigns == %{listed: 3, counted: 2}
      assert Shifu.status(agent).broken == []
    end

    test "has the list before a stop that was sent meanwhile", context do
      {:ok, agent} = open(context, plugins: [Counter])
      :ok = Shifu.stop(agent, "s1", :run)
      assert [[Counter]] = lists(context)
    end

    test "writes an empty list without :plugins", context do
      {:ok, _agent} = open(context)
      await(fn -> lists(context) == [[]] end)
    end

    test "takes no tools or branches without :plugins", context do
      assert open(context, tools: %{"a" => Counter}) == {:error, {:needs_plugins, :tools}}

      assert open(context, branches: %{"a" => [plugins: []]}) ==
               {:error, {:needs_plugins, :branches}}
    end

    test "checks the branches", context do
      for {branches, reason} <- [
            {%{a: [plugins: []]}, {:invalid_branch, :a, :name_not_a_string}},
            {%{"a" => []}, {:invalid_branch, "a", :needs_plugins}},
            {%{"a" => [plugins: [Counter, Counter]]},
             {:invalid_branch, "a", {:duplicate_plugin, Counter}}},
            {[a: 1], {:invalid_option, {:branches, :not_a_map}}}
          ] do
        assert open(context, plugins: [], branches: branches) == {:error, reason}
      end

      assert Tape.read(context.tape) == {:ok, []}
    end
  end

  describe "opened again" do
    setup context do
      {:ok, agent} = open(context, plugins: [Counter])
      :ok = send_and_wait(agent, "m1", "hi")
      :ok = Shifu.add_plugin(agent, {Counter, as: :more, step: 3})
      _state = rest(context)
      before = Shifu.status(agent)
      :ok = Shifu.close_session(context.id)
      %{before: before}
    end

    test "without :plugins has the plugins, their order and the state of before", context do
      {:ok, agent} = open(context)
      assert Shifu.status(agent) == context.before
      assert lists(context) == [[Counter], [Counter, {Counter, :more}]]
    end

    test "with what was given the last time keeps what was changed", context do
      {:ok, agent} = open(context, plugins: [Counter])
      assert Shifu.status(agent) == context.before
      assert length(lists(context)) == 2
    end

    test "with another list writes and uses that one", context do
      {:ok, agent} = open(context, plugins: [{Counter, step: 5}])
      assert Shifu.status(agent).assigns == %{counted: 5}
      assert List.last(lists(context)) == [Counter]
      assert length(lists(context)) == 3

      # That is what was given the last time now.
      :ok = Shifu.close_session(context.id)
      {:ok, _agent} = open(context, plugins: [{Counter, step: 5}])
      assert length(lists(context)) == 3
    end

    test "with other branches writes them", context do
      {:ok, _agent} =
        open(context, plugins: [Counter], branches: %{"b" => [plugins: [Counter]]})

      await(fn -> length(lists(context)) == 3 end)
    end
  end

  describe "a Tape from before the list was on it" do
    @moduletag :tmp_dir

    # Written by Shifu as of 1a8f641, with a Toolbox and the default loop.
    setup context do
      File.cp!(
        "test/fixtures/tape_without_configured.jsonl",
        Path.join(context.tmp_dir, "old.jsonl")
      )

      storage = {Shifu.Tape.Jsonl, dir: context.tmp_dir}
      on_exit(fn -> Shifu.close_session("old") end)
      %{id: "old", storage: storage, tape: Tape.new("old", storage)}
    end

    test "needs :plugins, and has the list from there on", context do
      assert open(context) == {:error, :no_plugin_list}

      tools = %{
        "model" => [run: &__MODULE__.run/2, output_schema: Shifu.DefaultLoop.answer_schema()],
        "search" => [run: &__MODULE__.run/2]
      }

      {:ok, agent} = open(context, plugins: [{Toolbox, tools: tools}, DefaultLoop])
      await(fn -> lists(context) == [[Toolbox, DefaultLoop]] end)
      assert %{position: 9, broken: []} = Shifu.status(agent)

      :ok = Shifu.close_session("old")
      {:ok, agent} = open(context)
      assert %{position: 9} = Shifu.status(agent)
    end
  end

  describe "options" do
    test "that can't be read again fail the start, which says where and not what", context do
      secret = "hunter2"

      for value <- [
            fn -> secret end,
            self(),
            make_ref(),
            %{a: [1, {self(), secret}]},
            %{self() => secret},
            [secret | self()]
          ] do
        result =
          Shifu.start_session(
            id: context.id,
            tape: context.storage,
            plugins: [{Counter, as: :a, key: value}]
          )

        assert result == {:error, {:unstorable_option, {Counter, :a}, :key}}
      end

      assert Tape.read(context.tape) == {:ok, []}
    end

    test "are checked in :branches too", context do
      opts = [id: context.id, tape: context.storage, plugins: []]

      branches = %{"b" => [plugins: [{Counter, key: fn -> 1 end}]]}

      assert Shifu.start_session(Keyword.put(opts, :branches, branches)) ==
               {:error, {:unstorable_option, Counter, :key}}
    end

    test "may hold named functions", context do
      {:ok, _agent} = open(context, plugins: [{Counter, key: &__MODULE__.run/2}])
      await(fn -> length(lists(context)) == 1 end)
    end
  end

  describe "a Tape that names a module that is gone" do
    test "fails the start, and a new list opens it", context do
      list = %{plugins: [{Shifu.GoneForGood, []}], tools: %{}, branches: %{}}
      entry = Entry.configured(Map.put(list, :given, list))
      :ok = Tape.append(context.tape, 0, [Entry.put_position(entry, 1, DateTime.utc_now())])

      assert {:error, {:not_a_plugin, Shifu.GoneForGood}} = open(context)
      assert {:error, _gone} = Shifu.status(Shifu.agent(context.id))

      {:ok, _agent} = open(context, plugins: [Counter])
      await(fn -> List.last(lists(context)) == [Counter] end)
    end
  end

  describe "a Tape that can't be read at the start" do
    test "gives the reason, and leaves no Session", context do
      FaultyTape.break(context.faults, :read, :error)
      assert open(context, plugins: [Counter]) == {:error, :broken}
      assert Shifu.Kernel.Names.whereis({:session, context.id}) == nil
    end

    test "gives up after the storage timeout", context do
      FaultyTape.break(context.faults, :load_snapshot, fn _id, _opts ->
        receive(do: (:never -> :ok))
      end)

      assert open(context, plugins: [Counter], storage_timeout: 100) ==
               {:error, :storage_timeout}
    end
  end

  describe "a model" do
    test "sees no tool that changes the plugins", context do
      test = self()

      sees = fn session ->
        send(test, {:tools, Map.keys(session.tools)})
        :pass
      end

      {:ok, agent} = open(context, plugins: [{Step, propose: sees}])
      :ok = send_and_wait(agent, "m1", "hi")
      assert_receive {:tools, []}
    end
  end
end
