defmodule Shifu.ReadmeTest do
  # Runs the code of the README as it stands there.
  use ExUnit.Case, async: true

  @readme File.read!("README.md")
  @dir ~s("tapes")

  defp blocks(from, to) do
    [_before, part] = String.split(@readme, from)
    [part, _after] = String.split(part, to)
    for [_all, code] <- Regex.scan(~r/```elixir\n(.*?)```/s, part), do: code
  end

  @tag :tmp_dir
  test "getting started runs the tool, and the Tape is where it says", %{tmp_dir: dir} do
    on_exit(fn -> Shifu.close_session("notes") end)
    [plugin, run] = blocks("## Getting started\n", "\n## Forks\n")
    # Only where the Tape is is different.
    assert run =~ @dir
    code = plugin <> String.replace(run, @dir, "dir")

    assert {{:ok, "noted: buy milk"}, binding} = Code.eval_string(code, dir: dir)
    assert File.exists?(Path.join(dir, "notes/main.jsonl"))

    # As the README says, this is enough then.
    :ok = Shifu.close_session("notes")
    assert Shifu.start_session(id: "notes", tape: binding[:tape]) == {:ok, binding[:session]}
  end

  test "a fork answers, goes on and is closed" do
    [fork, go_on, close] = blocks("## Forks\n", "\n## Design\n")
    answer = fn _args, context -> {:ok, %{text: text(context), tools: []}} end
    toolbox = {Shifu.Toolbox, tools: %{"model" => [run: answer]}}

    {:ok, session} =
      Shifu.start_session(
        id: "readme_forks",
        tape: {Shifu.Tape.Memory, server: start_supervised!(Shifu.Tape.Memory)},
        plugins: Shifu.Held.name([toolbox, Shifu.SmallLoop])
      )

    on_exit(fn -> Shifu.close_session(session) end)
    :ok = Shifu.subscribe(session)

    {_ref, binding} = Code.eval_string(fork, session: session)
    assert_receive {:shifu, _id, {:entry, %{type: :call_finished, line: "main", data: first}}}
    assert %{outcome: :ok, value: "Find out why the tests are slow"} = first

    {_ref, binding} = Code.eval_string(go_on, binding)
    assert_receive {:shifu, _id, {:entry, %{type: :fork_reported, line: "main", data: second}}}
    assert %{outcome: :ok, value: "And which one is the slowest?"} = second

    assert {:ok, _binding} = Code.eval_string(close, binding)
    assert_receive {:shifu, _id, {:entry, %{type: :fork_closed, line: line}}}
    assert line == binding[:line]
  end

  # What the model was told last.
  defp text(%{session: %{assigns: %{messages: messages}}}), do: List.last(messages).content
end
