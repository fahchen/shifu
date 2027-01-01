defmodule Shifu.PluginListTest do
  @moduledoc "The list of plugins on the Tape: how a Session is opened with it."

  use Shifu.SessionCase, async: true

  import Shifu.Listed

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
    def apply_entry(session, %{type: :plugins_changed, data: data}),
      do: Shifu.Plugin.assign(session, :listed, length(data.plugins))

    def apply_entry(session, _entry), do: session

    defp refuse(%{type: :plugins_changed}, _answer), do: raise("asked about the list")
    defp refuse(_entry, answer), do: answer
  end

  defmodule Step do
    use Shifu.Scripted
  end

  def run(args, _context), do: {:ok, args}

  describe "the first start" do
    test "writes the list, which no plugin is asked about and each sees", context do
      tools = %{"lint" => [run: &__MODULE__.run/2]}
      forks = %{"research" => [plugins: [Counter]]}
      plugins = [Sees, {Counter, step: 2}, {Toolbox, tools: tools}]

      {:ok, session} =
        open(context, plugins: plugins, tools: %{"lint" => Toolbox}, forks: forks)

      :ok = send_and_wait(session, "m1", "hi")
      assert {:ok, %{"main" => [first, _run, input | _end]}} = Tape.read(context.tape)
      assert %Entry{number: 1, type: :plugins_changed, version: 2, data: data} = first
      assert %Entry{number: 3, type: :input_received} = input

      list = [{Sees, []}, {Counter, step: 2}, {Toolbox, tools: tools}]

      given = %{
        plugins: list,
        tools: %{"lint" => Toolbox},
        forks: %{"research" => [plugins: [{Counter, []}]]}
      }

      assert data == Map.merge(given, %{given: given, meta: %{}})
      _state = rest(context)
      assert Shifu.status(session).assigns == %{listed: 3, counted: 2}
      assert Shifu.status(session).broken == []
    end

    test "has the list before a stop that was sent meanwhile", context do
      {:ok, session} = open(context, plugins: [Counter])
      :ok = Shifu.stop(session, "s1", :run)
      assert [[Counter]] = lists(context)
    end

    test "writes an empty list without :plugins", context do
      {:ok, _session} = open(context)
      await(fn -> lists(context) == [[]] end)
    end

    test "takes no tools or forks without :plugins", context do
      assert open(context, tools: %{"a" => Counter}) == {:error, {:needs_plugins, :tools}}

      assert open(context, forks: %{"a" => [plugins: []]}) ==
               {:error, {:needs_plugins, :forks}}
    end

    test "checks the forks", context do
      for {forks, reason} <- [
            {%{a: [plugins: []]}, {:invalid_fork, :a, :name_not_a_string}},
            {%{"a" => []}, {:invalid_fork, "a", :needs_plugins}},
            {%{"a" => [plugins: [Counter, Counter]]},
             {:invalid_fork, "a", {:duplicate_plugin, Counter}}},
            {[a: 1], {:invalid_option, {:forks, :not_a_map}}}
          ] do
        assert open(context, plugins: [], forks: forks) == {:error, reason}
      end

      assert Tape.read(context.tape) == {:ok, %{}}
    end
  end

  describe "opened again" do
    setup context do
      {:ok, session} = open(context, plugins: [Counter])
      :ok = send_and_wait(session, "m1", "hi")
      :ok = Shifu.add_plugin(session, {Counter, as: :more, step: 3})
      _state = rest(context)
      before = Shifu.status(session)
      :ok = Shifu.close_session(context.id)
      %{before: before}
    end

    test "without :plugins has the plugins, their order and the state of before", context do
      {:ok, session} = open(context)
      assert Shifu.status(session) == context.before
      assert lists(context) == [[Counter], [Counter, {Counter, :more}]]
    end

    test "with what was given the last time keeps what was changed", context do
      {:ok, session} = open(context, plugins: [Counter])
      assert Shifu.status(session) == context.before
      assert length(lists(context)) == 2
    end

    test "with another list writes and uses that one", context do
      {:ok, session} = open(context, plugins: [{Counter, step: 5}])
      assert Shifu.status(session).assigns == %{counted: 5}
      assert List.last(lists(context)) == [Counter]
      assert length(lists(context)) == 3

      # That is what was given the last time now.
      :ok = Shifu.close_session(context.id)
      {:ok, _session} = open(context, plugins: [{Counter, step: 5}])
      assert length(lists(context)) == 3
    end

    test "with other forks writes them", context do
      {:ok, _session} =
        open(context, plugins: [Counter], forks: %{"b" => [plugins: [Counter]]})

      await(fn -> length(lists(context)) == 3 end)
    end
  end

  describe "a Tape with entries but no list" do
    test "needs :plugins, and has the list from there on", context do
      input =
        Entry.put_position(Entry.input_received("m1", "hi"), {"main", 1}, DateTime.utc_now())

      :ok = Tape.append(context.tape, "main", 0, [input])
      assert open(context) == {:error, :no_plugin_list}

      {:ok, _session} = open(context, plugins: [Counter])
      await(fn -> lists(context) == [[Counter]] end)

      :ok = Shifu.close_session(context.id)
      {:ok, session} = open(context)
      assert %{position: {"main", 2}, assigns: %{counted: 1}} = Shifu.status(session)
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

      assert Tape.read(context.tape) == {:ok, %{}}
    end

    test "are checked in :forks too", context do
      opts = [id: context.id, tape: context.storage, plugins: []]

      forks = %{"b" => [plugins: [{Counter, key: fn -> 1 end}]]}

      assert Shifu.start_session(Keyword.put(opts, :forks, forks)) ==
               {:error, {:unstorable_option, Counter, :key}}
    end

    test "may hold named functions", context do
      {:ok, _session} = open(context, plugins: [{Counter, key: &__MODULE__.run/2}])
      await(fn -> length(lists(context)) == 1 end)
    end
  end

  describe "a Tape that names a module that is gone" do
    test "fails the start, and a new list opens it", context do
      list = %{plugins: [{Shifu.GoneForGood, []}], tools: %{}, forks: %{}}
      entry = Entry.plugins_changed(Map.put(list, :given, list))
      entry = Entry.put_position(entry, {"main", 1}, DateTime.utc_now())
      :ok = Tape.append(context.tape, "main", 0, [entry])

      assert {:error, {:not_a_plugin, Shifu.GoneForGood}} = open(context)
      assert {:error, _gone} = Shifu.status(Shifu.thread(context.id))

      {:ok, _session} = open(context, plugins: [Counter])
      await(fn -> List.last(lists(context)) == [Counter] end)
    end
  end

  describe "a Tape that can't be read at the start" do
    test "gives the reason, and leaves no Session", context do
      FaultyTape.break(context.faults, :read, :error)
      assert open(context, plugins: [Counter]) == {:error, :broken}
      assert Shifu.Kernel.Names.whereis({:session, context.id}) == nil
    end

    test "gives up after the time limit of the storage", context do
      {adapter, opts} = context.storage
      :ok = :sys.suspend(opts[:server])
      context = %{context | storage: {adapter, [timeout: 100] ++ opts}}
      assert open(context, plugins: [Counter]) == {:error, :timeout}
    end
  end

  describe "a model" do
    test "sees no tool that changes the plugins", context do
      test = self()

      sees = fn state ->
        send(test, {:tools, Map.keys(state.tools)})
        :pass
      end

      {:ok, session} = open(context, plugins: [{Step, propose: sees}])
      :ok = send_and_wait(session, "m1", "hi")
      assert_receive {:tools, []}
    end
  end
end
