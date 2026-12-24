defmodule Shifu.Examples.FilesTest do
  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Examples.Files
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names

  @moduletag :tmp_dir

  # A model that asks for these tools at once, and then is done.
  defp ask(context, tools) do
    answer = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      tools = if length(messages) == 1, do: tools, else: []
      {:ok, %{text: "", tools: for({name, args} <- tools, do: %{name: name, args: args})}}
    end

    plugins = [{Files, root: context.tmp_dir}, DefaultLoop]
    agent = start(context, plugins: plugins, toolbox: %{"model" => [run: answer]})
    :ok = Shifu.send_input(agent, "m1", "go")
    await(fn -> List.last(types(context)) == :run_finished end)

    names = for {name, _args} <- tools, do: name
    finished = for %{type: :call_finished, data: data} <- entries(context), do: data
    calls = for %{type: :call_requested} = entry <- entries(context), into: %{}, do: call(entry)

    for %{outcome: outcome, value: value, call_id: id} <- finished,
        calls[id] in names,
        do: {outcome, value}
  end

  defp call(entry), do: {entry.position, entry.data.tool}

  test "creates and changes files", %{tmp_dir: dir} = context do
    assert [{:ok, "created"}] =
             ask(context, [{"new_file", %{"path" => "lib/a.ex", "content" => "one two"}}])

    assert File.read!(Path.join(dir, "lib/a.ex")) == "one two"

    context = %{context | id: context.id <> " again"}
    on_exit(fn -> Shifu.close_session(context.id) end)

    edits = [
      {"new_file", %{"path" => "lib/a.ex", "content" => ""}},
      {"edit_file", %{"path" => "lib/none.ex", "old" => "two", "new" => "2"}},
      {"edit_file", %{"path" => "lib/a.ex", "old" => "three", "new" => "3"}}
    ]

    assert Enum.sort(ask(context, edits)) ==
             [error: :eexist, error: :enoent, error: "the text is there 0 times"]

    context = %{context | id: context.id <> " and again"}
    on_exit(fn -> Shifu.close_session(context.id) end)
    edit = {"edit_file", %{"path" => "lib/a.ex", "old" => "two", "new" => "2"}}
    assert ask(context, [edit]) == [ok: "edited"]
    assert File.read!(Path.join(dir, "lib/a.ex")) == "one 2"
  end

  test "stays away from secrets and other directories, and needs all arguments", context do
    new = fn path -> {"new_file", %{"path" => path, "content" => ""}} end

    results =
      ask(context, [
        new.(".env"),
        new.("config/.env.prod/a"),
        new.("../a"),
        new.("/etc/a"),
        {"new_file", %{"path" => 1}},
        {"new_file", %{"path" => "a", "content" => "", "mode" => "777"}}
      ])

    assert [
             denied: ".env is off limits",
             denied: ".env is off limits",
             denied: "outside of the project",
             denied: "outside of the project",
             denied: {:invalid_args, missing},
             denied: {:invalid_args, unknown}
           ] = results

    assert Enum.join(missing) =~ "'content' is required"
    assert Enum.join(unknown) =~ "'mode'"
    assert File.ls!(context.tmp_dir) == []
  end

  # Two calls, so ten groups: the input, three times the model, and the end.
  for what <- [:agent, :session], group <- 1..11 do
    test "the Tape says what is in the directory: #{what} dies after group #{group}", context do
      FaultyTape.after_group(context.faults, unquote(group), fn ->
        if unquote(what) == :session,
          do: Process.exit(Names.whereis({:session, context.id}), :kill)

        Process.exit(self(), :kill)
      end)

      model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
        tools =
          case Enum.count(messages, &(&1.role == :assistant)) do
            0 -> [{"new_file", %{"path" => "a", "content" => "one"}}]
            1 -> [{"edit_file", %{"path" => "a", "old" => "one", "new" => "two"}}]
            2 -> []
          end

        {:ok, %{text: "", tools: for({name, args} <- tools, do: %{name: name, args: args})}}
      end

      opts = [
        plugins: [{Files, root: context.tmp_dir}, DefaultLoop],
        toolbox: %{"model" => [run: model, recover: :retry]}
      ]

      agent = start(context, opts)

      await(fn ->
        if Names.whereis({:session, context.id}) == nil, do: start_again(context, opts)
        Shifu.send_input(agent, "m1", "go") == :ok and List.last(types(context)) == :run_finished
      end)

      values = for %{type: :call_finished, data: data} <- entries(context), do: data.value
      assert ["created", "edited"] = Enum.filter(values, &is_binary/1)
      assert File.read!(Path.join(context.tmp_dir, "a")) == "two"
    end
  end

  # After a crash the name may still be taken for a moment.
  defp start_again(context, opts) do
    start(context, opts)
  rescue
    MatchError -> :not_yet
  end

  describe "after a crash" do
    setup %{tmp_dir: dir} do
      %{tools: tools} = Files.init(Shifu.agent("s_1"), root: dir)
      %{path: Path.join(dir, "a"), recover: Map.new(tools, &{&1.name, &1.recover})}
    end

    test "a new file is there or not", %{path: file, recover: recover} do
      created = fn -> recover["new_file"].(%{"path" => "a", "content" => "one"}, nil, nil) end
      assert created.() == :retry
      File.write!(file, "one")
      assert created.() == {:ok, "created"}
      File.write!(file, "on")
      assert created.() == :unknown
    end

    test "an edit is there or not", %{path: file, recover: recover} do
      args = %{"path" => "a", "old" => "one", "new" => "two"}
      edited = fn -> recover["edit_file"].(args, nil, nil) end
      assert edited.() == {:error, :enoent}
      File.write!(file, "one")
      assert edited.() == :retry
      File.write!(file, "two")
      assert edited.() == {:ok, "edited"}
      File.write!(file, "one two")
      assert edited.() == :unknown
    end
  end
end
