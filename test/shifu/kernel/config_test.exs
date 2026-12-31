defmodule Shifu.Kernel.ConfigTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Shifu.DefaultLoop
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Plugins
  alias Shifu.PluginCrash
  alias Shifu.Tool

  defmodule Lint do
    use Shifu.Scripted
  end

  defmodule OtherLint do
    use Shifu.Scripted
  end

  defmodule Empty do
    use Shifu.Plugin
  end

  # Without the help of `use Shifu.Plugin`.
  defmodule Plain do
    def propose(_session), do: :pass
    def check_entry(_session, _entry), do: :ok
  end

  def run(args, _context), do: {:ok, args}

  @tool %Tool{name: "lint", input_schema: %{}, output_schema: %{}, run: &__MODULE__.run/2}

  defp tool(fields \\ []), do: struct!(@tool, fields)
  defp brings(parts), do: [init: fn _thread -> parts end]

  # What the manager of a Session tells its agent, which is this process.
  defp started(plugins, tools \\ %{}) do
    with {:ok, _config} <- Config.new(plugins) do
      id = "config #{System.unique_integer([:positive])}"
      {:ok, _owner} = Registry.register(Shifu.Registry, {:agent, id}, nil)
      name = Names.via({:entry_pipelines, id})
      start_supervised!({Task.Supervisor, name: name}, id: {:entry_pipelines, id})
      server = start_supervised!(Shifu.Tape.Memory, id: {:tapes, id})
      tape = Shifu.Tape.new(id, {Shifu.Tape.Memory, server: server})
      start_supervised!({Shifu.Kernel.TapeWriter, id: id, tape: tape}, id: {:writer, id})

      {:ok, given} = Shifu.Kernel.PluginList.given(plugins: plugins, tools: tools)
      given = Shifu.Held.name(given)
      start_supervised!({Plugins, {id, fn -> given end}}, id: {:plugins, id})

      assert_receive {:"$gen_cast", {:plugin_manager, manager}}
      assert manager == Names.whereis({:plugin_manager, id})
      # A child that names no module is looked for on the whole code path, which takes
      # seconds while the other tests keep the code server busy.
      result =
        receive do
          {:"$gen_cast", {:setup, ^manager, result, false}} -> result
        after
          10_000 -> flunk("nothing from the manager\n#{diagnosis(manager, name)}")
        end

      with {:ok, setup} <- result, do: {:ok, setup.state, setup.children}
    end
  end

  # Where the manager and those it may wait for are, so that one failure is enough
  # to tell whether the search is slow or a message was lost.
  defp diagnosis(manager, pipelines) do
    parts =
      [manager: manager] ++
        for(name <- [:code_server, :erl_prim_loader], do: {name, Process.whereis(name)}) ++
        for pid <- Task.Supervisor.children(pipelines), do: {:pipeline, pid}

    at =
      for {part, pid} <- parts,
          do: {part, Process.info(pid, [:status, :message_queue_len, :current_stacktrace])}

    state =
      try do
        :sys.get_state(manager, 30_000)
      catch
        :exit, _reason -> :no_answer
      end

    inspect(%{at: at, state: state}, pretty: true, limit: :infinity)
  end

  test "plugins keep their order, and the kernel's options are not passed on to them" do
    lint = {Lint, on_crash: :skip, timeout: 50, init_timeout: 60, level: 2}
    assert {:ok, %Config{} = config} = Config.new([lint, Plain])

    assert config.plugins == [
             %PluginConfig{
               module: Lint,
               opts: [level: 2],
               on_crash: :skip,
               timeout: 50,
               init_timeout: 60
             },
             %PluginConfig{
               module: Plain,
               opts: [],
               on_crash: :skip,
               timeout: 5_000,
               init_timeout: 30_000
             }
           ]
  end

  defmodule Guard do
    use Shifu.Plugin, on_crash: :fail_run

    @impl Shifu.Plugin
    def check_entry(_session, _entry), do: :ok
  end

  test "a plugin says whether it may be skipped, and the application has the last word" do
    assert {:ok, config} = Config.new([Guard, {Guard, as: :other, on_crash: :skip}, Plain])
    assert Enum.map(config.plugins, & &1.on_crash) == [:fail_run, :skip, :skip]
  end

  test "a list from before that has what it was" do
    plugins = [{Lint, on_crash: :stop, level: 2}, {Plain, on_crash: :skip}, {Guard, []}]

    assert PluginList.plugins(%{plugins: plugins, tools: %{}, forks: %{}, given: nil}) ==
             [{Lint, on_crash: :fail_run, level: 2}, {Plain, on_crash: :skip}, {Guard, []}]

    assert Config.new(plugins) == {:error, {:invalid_option, Lint, {:on_crash, :stop}}}
  end

  test "each callback is for the plugins that have it" do
    assert {:ok, config} = Config.new([Plain, Lint])

    assert Map.new(config.pipeline, fn {name, plugins} ->
             {name, Enum.map(plugins, & &1.module)}
           end) ==
             %{
               init: [Lint],
               propose: [Plain, Lint],
               prepare_entry: [Lint],
               revise_entry: [Lint],
               check_entry: [Plain, Lint],
               apply_entry: [Lint]
             }
  end

  test "a plugin has a callback" do
    for module <- [Empty, Tool],
        do: assert(Config.new([module]) == {:error, {:no_callbacks, module}})
  end

  test "a module can be configured once without an alias, and once with each" do
    assert Config.new([Lint, Plain, {Lint, level: 2}]) == {:error, {:duplicate_plugin, Lint}}

    docs = {Lint, as: :docs, level: 2}
    assert Config.new([docs, Lint, docs]) == {:error, {:duplicate_plugin, {Lint, :docs}}}

    # The same alias of another module can't be mistaken for it.
    plugins = [Lint, docs, {Lint, as: :code}, {OtherLint, as: :docs}, {Plain, as: nil}]
    assert {:ok, config} = Config.new(plugins)

    assert Enum.map(config.plugins, &PluginConfig.id/1) ==
             [Lint, {Lint, :docs}, {Lint, :code}, {OtherLint, :docs}, Plain]

    assert Enum.at(config.plugins, 1).opts == [level: 2]
  end

  test "only a plugin can be configured, with options that make sense" do
    for wrong <- [Shifu.NoSuchPlugin, "Lint"],
        do: assert(Config.new([wrong]) == {:error, {:not_a_plugin, wrong}})

    for option <- [on_crash: :ignore, timeout: 0, init_timeout: nil],
        do: assert(Config.new([{Lint, [option]}]) == {:error, {:invalid_option, Lint, option}})

    assert Config.new([{Lint, as: "docs"}]) == {:error, {:invalid_option, Lint, {:as, "docs"}}}

    assert Config.new([Lint, {Lint, as: :docs, timeout: 0}]) ==
             {:error, {:invalid_option, {Lint, :docs}, {:timeout, 0}}}
  end

  describe "what a plugin brings" do
    test "is taken over at the start" do
      parts = %{tools: [tool()], private: %{count: 1}, children: [Agent]}
      assert {:ok, state, children} = started([{Lint, brings(parts)}, Plain])
      assert %{"lint" => {%Tool{name: "lint"}, :any, :any}} = state.config.tools
      assert state.session.private == %{Lint => %{count: 1}, Plain => %{}}
      assert children == [{Lint, [Agent]}]
    end

    test "belongs to one of several with the same module" do
      parts = fn count, name ->
        brings(%{tools: [tool(name: name)], private: %{count: count}, children: [Agent]})
      end

      plugins = [{Lint, parts.(1, "lint")}, {Lint, [as: :docs] ++ parts.(2, "lint_docs")}]
      assert {:ok, state, children} = started(plugins)
      assert state.session.private == %{Lint => %{count: 1}, {Lint, :docs} => %{count: 2}}
      assert children == [{Lint, [Agent]}, {{Lint, :docs}, [Agent]}]
      assert Map.keys(state.session.tools) == ["lint", "lint_docs"]
    end

    test "has to be right" do
      wrong_answers = [
        :ok,
        %{tool: []},
        %{tools: %{}},
        %{private: 1},
        %{children: 1},
        %{required_tools: "a"}
      ]

      for wrong <- wrong_answers do
        assert {:error, %PluginCrash{plugin: Empty, callback: :init, reason: reason}} =
                 answers(wrong)

        assert reason == {:invalid_answer, wrong}
      end
    end

    test "may leave linked processes, which are ended" do
      test = self()

      leave = fn _thread ->
        send(test, {:left, spawn_link(fn -> Process.sleep(:infinity) end)})
        %{private: %{count: 1}}
      end

      log =
        capture_log(fn ->
          assert {:ok, state, []} = started([Plain, {Lint, init: leave}])
          assert state.session.private[Lint] == %{count: 1}
        end)

      assert log =~ "ConfigTest.Lint.init left linked processes"
      assert_receive {:left, pid}
      monitor = Process.monitor(pid)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
    end

    test "keeps the Session from starting if it takes too long, or breaks" do
      for {answer, timeout, reason} <- [
            {fn _thread -> Process.sleep(:infinity) end, 50, :timeout},
            {fn _thread -> Process.exit(self(), :kill) end, 5_000, {:exit, :killed}},
            {fn _thread -> raise "oops" end, 5_000, %RuntimeError{message: "oops"}}
          ] do
        assert {:error, %PluginCrash{plugin: Lint, callback: :init, reason: ^reason}} =
                 started([Plain, {Lint, init: answer, init_timeout: timeout}])
      end
    end

    test "has more time than the other callbacks" do
      slow = fn _thread -> Process.sleep(60) && %{private: %{count: 1}} end
      assert {:ok, state, []} = started([{Lint, init: slow, timeout: 20}, Plain])
      assert state.session.private[Lint] == %{count: 1}

      # Only for that.
      assert [%PluginConfig{timeout: 20}, %PluginConfig{timeout: 5_000}] = state.config.plugins
    end

    defmodule Wrong do
      use Shifu.Plugin
      def init(_thread, opts), do: opts[:answer]
    end

    defp answers(answer) do
      with {:error, crash} <- started([{Wrong, answer: answer}]),
           do: {:error, %{crash | plugin: Empty}}
    end
  end

  describe "tools" do
    test "are what a model may ask for, unless they are internal" do
      schemas = [input_schema: %{type: "object", required: ["path"]}, output_schema: %{}]
      public = tool([name: "edit", description: "Edits."] ++ schemas)
      parts = %{tools: [tool(internal: true), public]}
      assert {:ok, state, []} = started([{Lint, brings(parts)}])
      offered = Map.new([description: "Edits."] ++ schemas)
      assert state.session.tools == %{"edit" => offered}
    end

    test "with the same name are an error, unless the application chooses" do
      plugins = [
        {Lint, brings(%{tools: [tool()]})},
        {OtherLint, brings(%{tools: [tool(background: true)]})}
      ]

      assert started(plugins) == {:error, {:duplicate_tool, "lint", [Lint, OtherLint]}}

      assert {:ok, state, []} = started(plugins, %{"lint" => OtherLint})
      assert {%Tool{background: true}, _input, _output} = state.config.tools["lint"]
      assert {:ok, state, []} = started(plugins, %{"lint" => Lint})
      assert {%Tool{background: false}, _input, _output} = state.config.tools["lint"]

      assert started(plugins, %{"lint" => Empty}) == {:error, {:no_such_tool, "lint", Empty}}

      docs = {Lint, [as: :docs] ++ brings(%{tools: [tool(background: true)]})}
      plugins = [hd(plugins), docs]
      assert started(plugins) == {:error, {:duplicate_tool, "lint", [Lint, {Lint, :docs}]}}

      assert {:ok, state, []} = started(plugins, %{"lint" => {Lint, :docs}})
      assert {%Tool{background: true}, _input, _output} = state.config.tools["lint"]
    end

    test "have to be right" do
      for {field, wrong} <- [
            name: :lint,
            run: &Function.identity/1,
            description: :lint,
            timeout: 0,
            background: nil,
            internal: :yes
          ] do
        tool = tool([{field, wrong}])

        assert started([{Lint, brings(%{tools: [tool]})}]) ==
                 {:error, {:invalid_tool, Lint, {tool.name, field}}}
      end

      assert started([{Lint, brings(%{tools: [:lint]})}]) ==
               {:error, {:invalid_tool, Lint, :lint}}

      for schema <- [%{type: "objekt"}, %{type: {:a, 1}}, :object, nil],
          field <- [:input_schema, :output_schema] do
        assert {:error, {:invalid_tool, Lint, {"lint", ^field, _reason}}} =
                 started([{Lint, brings(%{tools: [tool([{field, schema}])]})}])
      end
    end
  end

  describe "a schema" do
    test "for the arguments is needed by a tool that models see" do
      bare = %Tool{name: "lint", run: &__MODULE__.run/2}
      missing = {:error, {:invalid_tool, Lint, {"lint", :input_schema, :missing}}}
      assert started([{Lint, brings(%{tools: [bare]})}]) == missing

      # Anything goes if the tool says so, or if only plugins use it.
      for tool <- [%{bare | input_schema: %{}}, %{bare | internal: true}] do
        assert {:ok, state, []} = started([{Lint, brings(%{tools: [tool]})}])
        assert {^tool, :any, :any} = state.config.tools["lint"]
      end
    end

    test "for the value is shown to models as one that allows anything if it is missing" do
      bare = %Tool{name: "lint", run: &__MODULE__.run/2, input_schema: %{}}
      assert {:ok, state, []} = started([{Lint, brings(%{tools: [bare]})}])
      assert %{"lint" => %{output_schema: schema}} = state.session.tools
      assert schema == %{}
    end
  end

  describe "a tool that a plugin requires" do
    test "keeps the Session from starting if nobody brings it" do
      requires = {Lint, brings(%{required_tools: ["lint", "model"]})}
      bring = fn names -> {OtherLint, brings(%{tools: Enum.map(names, &tool(name: &1))})} end

      assert started([requires]) == {:error, {:missing_tool, "lint", Lint}}

      assert started([put_in(requires, [Access.elem(1), :as], :docs)]) ==
               {:error, {:missing_tool, "lint", {Lint, :docs}}}

      assert started([requires, bring.(["lint"])]) == {:error, {:missing_tool, "model", Lint}}
      assert {:ok, _state, []} = started([requires, bring.(["model", "lint"])])
    end

    test "is there if the application chose it, or if the plugin brings it itself" do
      own = {Lint, brings(%{tools: [tool()], required_tools: ["lint"]})}
      assert {:ok, _state, []} = started([own])

      other = {OtherLint, brings(%{tools: [tool()]})}
      assert {:ok, _state, []} = started([own, other], %{"lint" => OtherLint})
    end

    test "is the model for the default Loop" do
      assert started([DefaultLoop]) == {:error, {:missing_tool, "model", DefaultLoop}}
      model = {Lint, brings(%{tools: [tool(name: "model", internal: true)]})}
      assert {:ok, _state, []} = started([DefaultLoop, model])
    end
  end

  test "a throw and an exit count as a crash too" do
    for {kind, function} <- [throw: fn -> throw(:up) end, exit: fn -> exit(:up) end] do
      assert {:crash, %PluginCrash{reason: {^kind, :up}, stacktrace: [_call | _callers]}} =
               PluginConfig.call(%PluginConfig{module: Enum}, :map, [
                 [1],
                 fn _one -> function.() end
               ])
    end

    assert {:crash, %PluginCrash{reason: :bad, stacktrace: []}} =
             PluginConfig.wrong_answer(%PluginConfig{module: Empty}, :propose, :bad)
  end
end
