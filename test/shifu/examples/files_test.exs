defmodule Shifu.Examples.FilesTest do
  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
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
             denied: ".env is off limits",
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
