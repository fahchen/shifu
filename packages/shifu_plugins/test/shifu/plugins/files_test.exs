defmodule Shifu.Plugins.FilesTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Files

  @moduletag :tmp_dir

  # A model that asks for these tools at once, and then is done.
  defp ask(context, tools) do
    answer = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      tools = if length(messages) == 1, do: tools, else: []
      {:ok, %{text: "", tools: for({name, args} <- tools, do: %{name: name, args: args})}}
    end

    plugins = [{Files, root: context.tmp_dir}, DefaultLoop]
    session = start(context, plugins: plugins, toolbox: %{"model" => [run: answer]})
    :ok = send_and_wait(session, "m1", "go")
    await(fn -> done?(context) end)

    names = for {name, _args} <- tools, do: name
    finished = for %{type: :call_finished, data: data} <- entries(context), do: data
    calls = for %{type: :call_requested} = entry <- entries(context), into: %{}, do: call(entry)

    for %{outcome: outcome, value: value, call_id: id} <- finished,
        calls[id] in names,
        do: {outcome, value}
  end

  # The Run in which the model has nothing more to ask for is over.
  defp done?(context) do
    match?(
      [%{type: :run_finished}, %{data: %{value: %{tools: []}}} | _earlier],
      context |> entries() |> Enum.reject(&(&1.type == :run_restarted)) |> Enum.reverse()
    )
  end

  defp call(entry), do: {Entry.position(entry), entry.data.tool}

  test "creates and changes files", %{tmp_dir: dir} = context do
    assert [{:ok, "created"}] =
             ask(context, [{"new_file", %{"path" => "lib/a.ex", "content" => "one two"}}])

    assert File.read!(Path.join(dir, "lib/a.ex")) == "one two"

    context = %{context | id: context.id <> " again"}

    edits = [
      {"new_file", %{"path" => "lib/a.ex", "content" => ""}},
      {"edit_file", %{"path" => "lib/none.ex", "old" => "two", "new" => "2"}},
      {"edit_file", %{"path" => "lib/a.ex", "old" => "three", "new" => "3"}}
    ]

    assert Enum.sort(ask(context, edits)) ==
             [error: :eexist, error: :enoent, error: "the text is there 0 times"]

    context = %{context | id: context.id <> " and again"}
    edit = {"edit_file", %{"path" => "lib/a.ex", "old" => "two", "new" => "2"}}
    File.chmod!(Path.join(dir, "lib/a.ex"), 0o755)
    assert ask(context, [edit]) == [ok: "edited"]
    assert File.read!(Path.join(dir, "lib/a.ex")) == "one 2"
    # Whoever could run it still can.
    assert Bitwise.band(File.stat!(Path.join(dir, "lib/a.ex")).mode, 0o777) == 0o755
  end

  test "stays away from secrets and other directories, and needs all arguments", context do
    new = fn path -> {"new_file", %{"path" => path, "content" => ""}} end

    results =
      ask(context, [
        new.(".env"),
        new.("config/.env.prod/a"),
        new.(".ENV"),
        new.("../a"),
        new.("/etc/a"),
        {"new_file", %{"path" => 1}},
        {"new_file", %{"path" => "a", "content" => "", "mode" => "777"}}
      ])

    assert [
             denied: {:invalid_args, unknown},
             denied: {:invalid_args, missing},
             error: ".env is off limits",
             error: ".env is off limits",
             error: ".env is off limits",
             error: "outside of the project",
             error: "outside of the project"
           ] = Enum.sort(results)

    assert Enum.join(missing) =~ "'content' is required"
    assert Enum.join(unknown) =~ "'mode'"
    assert File.ls!(context.tmp_dir) == []
  end

  # What a tool answers, without a Session.
  defp use_tool(dir, name, args, opts \\ []) do
    %{tools: tools} = Files.init(Shifu.thread("files"), [root: dir] ++ opts)
    Enum.find(tools, &(&1.name == name)).run.(args, nil)
  end

  test "reads text files, up to a size", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "a"), "één")
    File.write!(Path.join(dir, "b"), <<0xFF>>)
    read = &use_tool(dir, "read_file", %{"path" => &1}, &2)

    assert read.("a", max_bytes: 5) == {:ok, "één"}
    assert read.("a", max_bytes: 4) == {:error, "5 bytes are more than 4"}
    assert read.("b", []) == {:error, "not a text file"}
    assert read.("none", []) == {:error, :enoent}
    assert read.(".", []) == {:error, "not a file"}
  end

  test "takes only options that make sense, and doesn't show them", %{tmp_dir: dir} do
    for {option, wrong} <- [
          root: ~c"whisper",
          root: "",
          max_bytes: "whisper",
          max_bytes: nil,
          max_bytes: 0
        ] do
      opts = Keyword.put([root: dir], option, wrong)
      error = assert_raise ArgumentError, fn -> Files.init(Shifu.thread("files"), opts) end
      assert error.message =~ "#{inspect(option)} has to be"
      refute error.message =~ "whisper"
    end
  end

  test "names an option it doesn't know, or that is missing, and shows no value" do
    for {opts, said} <- [
          {[root: "whisper", rot: "whisper"], "unknown or repeated options [:rot]"},
          {[max_bytes: 4711], "the option :root is missing"}
        ],
        do: assert_raise(ArgumentError, said, fn -> Files.init(Shifu.thread("files"), opts) end)
  end

  test "leaves no copy behind if it can't take the place of the file", %{tmp_dir: dir} do
    path = Path.join(dir, "a")
    size = 50_000_000
    File.write!(path, ["one", String.duplicate("a", size)])
    args = %{"path" => "a", "old" => "one", "new" => "two"}
    edit = Task.async(fn -> use_tool(dir, "edit_file", args, max_bytes: 2 * size) end)

    # Held back while it writes the copy, until there is a directory in the place of the file.
    :ok = copied(dir)
    true = :erlang.suspend_process(edit.pid)
    File.rm!(path)
    File.mkdir!(path)
    true = :erlang.resume_process(edit.pid)

    assert Task.await(edit) == {:error, :eisdir}
    assert File.ls!(dir) == ["a"]
  end

  # Without a pause, as the copy is soon complete.
  defp copied(dir), do: if(length(File.ls!(dir)) == 2, do: :ok, else: copied(dir))

  test "reads a range of lines, counted from 1", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "a"), "one\ntwo\nthree\nfour")

    read = fn args, opts -> use_tool(dir, "read_file", Map.put(args, "path", "a"), opts) end

    assert read.(%{"start_line" => 2, "end_line" => 3}, []) == {:ok, "two\nthree\n"}
    assert read.(%{"start_line" => 3}, []) == {:ok, "three\nfour"}
    assert read.(%{"end_line" => 1}, []) == {:ok, "one\n"}
    assert read.(%{"start_line" => 2, "end_line" => 9}, []) == {:ok, "two\nthree\nfour"}

    assert read.(%{"start_line" => 5}, []) ==
             {:error, "the range starts past the end of the file"}

    assert read.(%{"start_line" => 3, "end_line" => 2}, []) ==
             {:error, "start_line is after end_line"}

    assert read.(%{"start_line" => 0}, []) == {:error, "start_line has to be a positive integer"}
    assert read.(%{"end_line" => "2"}, []) == {:error, "end_line has to be a positive integer"}

    assert read.(%{"start_line" => 2, "end_line" => 3}, max_bytes: 8) ==
             {:error, "10 bytes are more than 8"}

    File.write!(Path.join(dir, "big"), "one\n" <> String.duplicate("x", 20) <> "\nthree\n")

    assert use_tool(dir, "read_file", %{"path" => "big"}, max_bytes: 10) ==
             {:error, "31 bytes are more than 10"}

    assert use_tool(dir, "read_file", %{"path" => "big", "start_line" => 3, "end_line" => 3},
             max_bytes: 10
           ) == {:ok, "three\n"}

    File.write!(Path.join(dir, "raw"), <<"one\n", 0xFF, "\n">>)

    assert use_tool(dir, "read_file", %{"path" => "raw", "start_line" => 2, "end_line" => 2}) ==
             {:error, "not a text file"}

    assert use_tool(dir, "read_file", %{"path" => ".", "start_line" => 1}) ==
             {:error, "not a file"}

    assert use_tool(dir, "read_file", %{"path" => "none", "start_line" => 1}) == {:error, :enoent}

    File.write!(Path.join(dir, "shut"), "one\n")
    File.chmod!(Path.join(dir, "shut"), 0o000)

    assert use_tool(dir, "read_file", %{"path" => "shut", "start_line" => 1}) ==
             {:error, :eacces}

    File.chmod!(Path.join(dir, "shut"), 0o644)

    File.write!(Path.join(dir, "empty"), "")

    assert use_tool(dir, "read_file", %{"path" => "empty", "start_line" => 1}) ==
             {:error, "the range starts past the end of the file"}
  end

  test "the model can ask for a range of lines", %{tmp_dir: dir} = context do
    File.write!(Path.join(dir, "a"), "one\ntwo\nthree\n")

    assert ask(context, [
             {"read_file", %{"path" => "a", "start_line" => 2, "end_line" => 2}}
           ]) == [ok: "two\n"]
  end

  test "no link leads out of the root or to a secret", %{tmp_dir: dir} do
    root = Path.join(dir, "root")
    File.mkdir_p!(Path.join(root, "lib"))

    for file <- ["secret", "root/.env", "root/lib/a"],
        do: File.write!(Path.join(dir, file), "one")

    links = [
      {"../secret", "up"},
      {Path.join(dir, "secret"), "absolute"},
      {"..", "parent"},
      {".env", "env"},
      {"lib", "inside"}
    ]

    for {to, link} <- links, do: File.ln_s!(to, Path.join(root, link))

    for tool <- ["read_file", "edit_file", "new_file"],
        {path, reason} <- [
          {"up", "outside of the project"},
          {"absolute", "outside of the project"},
          {"parent/secret", "outside of the project"},
          {"parent/new", "outside of the project"},
          {"env", ".env is off limits"}
        ] do
      args = %{"path" => path, "old" => "one", "new" => "two", "content" => "two"}
      assert {tool, path, use_tool(root, tool, args)} == {tool, path, {:error, reason}}
    end

    assert File.read!(Path.join(dir, "secret")) == "one"
    assert File.read!(Path.join(root, ".env")) == "one"
    assert Enum.sort(File.ls!(dir)) == ["root", "secret"]
    assert use_tool(root, "read_file", %{"path" => "inside/a"}) == {:ok, "one"}
  end

  test "edits of one file at the same time all stay", %{tmp_dir: dir} do
    numbers = Enum.map(1..50, &"<#{&1}>")
    File.write!(Path.join(dir, "a"), numbers)

    edits =
      Task.async_stream(
        numbers,
        &use_tool(dir, "edit_file", %{"path" => "a", "old" => &1, "new" => "."}),
        max_concurrency: 50
      )

    assert Enum.all?(edits, &(&1 == {:ok, {:ok, "edited"}}))
    assert File.read!(Path.join(dir, "a")) == String.duplicate(".", 50)
    assert File.ls!(dir) == ["a"]
  end

  # Three Runs, two with a call, so no more than 17 groups: the list of plugins, the input,
  # the start and the end of each Run, and two for each call.
  for what <- [:thread, :session], group <- 1..17 do
    test "the model finds out what is in the directory: #{what} dies after group #{group}",
         context do
      FaultyTape.after_group(context.faults, unquote(group), fn -> die(unquote(what)) end)

      opts = [
        plugins: [{Files, root: context.tmp_dir}, DefaultLoop],
        toolbox: %{"model" => [run: &careful/2]}
      ]

      session = start(context, opts)

      await(fn ->
        if Names.whereis({:session, context.id}) == nil, do: start_again(context, opts)
        send_and_wait(session, "m1", "go") == :ok and done?(context)
      end)

      assert File.read!(Path.join(context.tmp_dir, "a")) == "two"
      finished = for %{type: :call_finished, data: data} <- entries(context), do: data
      lost = Enum.count(finished, &(&1.outcome == :unknown))
      # At most the one that was going on then, or about to start.
      assert lost <= 1
    end
  end

  # Tries again what may not have been done. The answer to that says whether it was.
  defp careful(_args, %{session: %{assigns: %{messages: messages}}}) do
    results = for %{role: :tool, name: name, content: content} <- messages, do: {name, content}
    missing = "the text is there 0 times"

    tools =
      cond do
        {"edit_file", {:ok, "edited"}} in results or {"edit_file", {:error, missing}} in results ->
          []

        {"new_file", {:ok, "created"}} in results or {"new_file", {:error, :eexist}} in results ->
          [{"edit_file", %{"path" => "a", "old" => "one", "new" => "two"}}]

        true ->
          [{"new_file", %{"path" => "a", "content" => "one"}}]
      end

    {:ok, %{text: "", tools: for({name, args} <- tools, do: %{name: name, args: args})}}
  end
end
