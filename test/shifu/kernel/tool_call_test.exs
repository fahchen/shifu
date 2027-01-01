defmodule Shifu.Kernel.ToolCallTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Shifu.Kernel.Schema
  alias Shifu.Kernel.ToolCall
  alias Shifu.Tool
  alias Shifu.Tool.Context

  @moduletag :capture_log

  # The thread is this process, which hears of any output.
  defp job(run, fields \\ []) do
    fields = [name: "lint", input_schema: %{}, run: run] ++ fields
    tool = struct!(Tool, fields)
    {:ok, output} = Schema.build(tool.output_schema)

    about = %{
      session_id: "s",
      call_id: {"main", 3},
      line: "main",
      thread: self(),
      session: nil
    }

    ToolCall.job({tool, nil, output}, %{"a" => 1}, about, 0)
  end

  # As the kernel has it run.
  defp task(job, try \\ 1) do
    supervisor = start_supervised!(Task.Supervisor, id: make_ref())
    Task.Supervisor.async_nolink(supervisor, fn -> job.run.(try) end)
  end

  defp run(run, fields \\ []), do: run |> job(fields) |> task() |> Task.await()

  test "has the limits of the tool, and the ID of the call" do
    limits = [timeout: 7, max_retries: 1, retry_delay: 2, max_retry_delay: 3]
    job = job(fn _args, _context -> :ok end, limits)

    assert Map.delete(job, :run) ==
             Map.new([id: {"main", 3}, failures: 0, resend: false] ++ limits)
  end

  test "gives the function its arguments and a context, and says which try has output" do
    thread = self()

    task =
      task(
        job(fn %{"a" => 1}, %Context{call_id: {"main", 3}, thread: ^thread} = context ->
          {:ok, context.emit.("half")}
        end),
        2
      )

    assert_receive {:"$gen_call", from, {:output, {"main", 3}, 2, "half"}}
    GenServer.reply(from, :ok)
    assert Task.await(task) == {:ok, :ok, []}
  end

  test "takes what the function returns for what it is" do
    assert run(fn _args, _context -> :ok end) == {:ok, nil, []}
    assert run(fn _args, _context -> {:error, :no} end) == {:error, :no, []}
    assert run(fn _args, _context -> {:unknown, 1, assigns: %{}} end) == {:unknown, 1, []}

    assert {:ok, 1, [%{type: :assigns_changed, data: %{by: "lint"}}]} =
             run(fn _args, _context -> {:ok, 1, assigns: %{b: 2}} end)

    assert run(fn _args, _context -> {:rewind, :last_input, "again"} end) ==
             {:ok, nil, {:rewind, :last_input, "again"}}

    for returned <- [:oops, {:done, 1}, {:ok, 1, 2}] do
      assert {:error, {:invalid_output, [_message], ^returned}, []} =
               run(fn _args, _context -> returned end)
    end

    assert {:error, {:invalid_output, [_message], "1"}, []} =
             run(fn _args, _context -> {:ok, "1"} end, output_schema: %{type: "integer"})
  end

  test "tells that the function broke, and logs it without the arguments" do
    log =
      capture_log(fn ->
        assert {:error, {:exit, "** (FunctionClauseError) " <> _text}, []} =
                 run(fn args, _context -> String.length(args) end)
      end)

    assert log =~ ~s(the call {"main", 3} of s broke)
    refute log =~ ~s("a")
  end

  describe "what the function was linked to ends when it breaks" do
    test "with the reason it broke for" do
      test = self()

      ways = [
        {fn -> raise "oops" end, &match?({%RuntimeError{message: "oops"}, [_call | _calls]}, &1)},
        {fn -> throw(:oops) end, &match?({{:nocatch, :oops}, [_call | _calls]}, &1)},
        {fn -> exit(:oops) end, &(&1 == :oops)}
      ]

      for {break, reason?} <- ways do
        task =
          task(
            job(fn _args, _context ->
              send(test, {:helper, spawn_link(fn -> Process.sleep(:infinity) end)})
              receive(do: (:go_on -> break.()))
            end)
          )

        assert_receive {:helper, helper}
        monitor = Process.monitor(helper)
        send(task.pid, :go_on)

        assert_receive {:DOWN, ^monitor, :process, ^helper, reason}
        assert reason?.(reason)
        # What it was linked to before is left alone: its supervisor.
        assert {:error, {:exit, _text}, []} = Task.await(task)
      end
    end

    test "unless it traps exits, or the end is a normal one" do
      test = self()

      task =
        task(
          job(fn _args, _context ->
            spawn_link(fn ->
              Process.flag(:trap_exit, true)
              send(test, :ready)
              receive(do: ({:EXIT, _from, reason} -> send(test, {:told, reason})))
            end)

            receive(do: (:go_on -> exit(:oops)))
          end)
        )

      assert_receive :ready
      send(task.pid, :go_on)
      assert_receive {:told, :oops}
      assert {:error, {:exit, _text}, []} = Task.await(task)

      assert {:error, {:exit, _text}, []} =
               run(fn _args, _context ->
                 send(test, {:left, spawn_link(fn -> Process.sleep(:infinity) end)})
                 exit(:normal)
               end)

      assert_receive {:left, left}
      assert Process.alive?(left)
      Process.exit(left, :kill)
    end
  end

  test "lets the function receive messages" do
    test = self()

    task =
      task(
        job(fn _args, _context ->
          Process.flag(:trap_exit, true)
          ref = make_ref()
          send(test, {:ready, ref})
          chunks = for _chunk <- 1..2, do: receive(do: ({^ref, chunk} -> chunk))
          spawn_link(fn -> exit(:oops) end)
          {:ok, chunks}
        end)
      )

    assert_receive {:ready, ref}
    send(task.pid, :stray)
    for chunk <- 1..3, do: send(task.pid, {ref, chunk})
    assert Task.await(task) == {:ok, [1, 2], []}
  end
end
