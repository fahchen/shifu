defmodule Shifu.TapeContract do
  @moduledoc """
  What every Tape adapter must do.

  A test module uses it and has a `setup` that returns `storage: spec`, with
  storage that is empty for each test.
  """

  alias Shifu.Entry
  alias Shifu.Tape

  defmacro __using__(_opts) do
    quote do
      import Shifu.TapeContract, only: [entry: 2, entry: 3, read_until: 2, write_groups: 2]

      alias Shifu.Tape

      setup %{storage: storage} do
        %{tape: Tape.new("s_1", storage)}
      end

      test "a new Tape is empty", %{tape: tape} do
        assert Tape.read(tape) == {:ok, %{}}
        assert Tape.load_snapshot(tape, "main") == {:ok, nil}
      end

      test "groups are read back in order, after any number", %{tape: tape} do
        [first, second, third] = entries = [entry(1, "a"), entry(2, "b"), entry(3, "c")]

        assert Tape.append(tape, "main", 0, [first, second]) == :ok
        assert Tape.append(tape, "main", 2, [third]) == :ok

        assert Tape.read(tape) == {:ok, %{"main" => entries}}
        assert Tape.read(tape, %{"main" => 1}) == {:ok, %{"main" => [second, third]}}
        assert Tape.read(tape, %{"main" => 3}) == {:ok, %{}}
      end

      test "each line has numbers of its own", %{tape: tape} do
        main = [entry(1, "a"), entry(2, "b")]
        fork = [entry("2", 1, "c")]
        below = [entry("2/1", 1, "d"), entry("2/1", 2, "e")]

        assert Tape.append(tape, "main", 0, main) == :ok
        assert Tape.append(tape, "2", 0, fork) == :ok
        assert Tape.append(tape, "2/1", 0, below) == :ok

        assert Tape.read(tape) == {:ok, %{"main" => main, "2" => fork, "2/1" => below}}

        assert Tape.read(tape, %{"main" => 2, "2/1" => 1}) ==
                 {:ok, %{"2" => fork, "2/1" => [entry("2/1", 2, "e")]}}

        assert Tape.append(tape, "2", 0, [entry("2", 1, "other")]) == {:error, :conflict}
      end

      test "lines are written at once, each by its own writer, without a loss", %{tape: tape} do
        written =
          for line <- ["main", "2"], into: %{} do
            {line, for(number <- 1..1_000, do: entry(line, number, {line, number}))}
          end

        written
        |> Task.async_stream(
          fn {line, entries} ->
            for %{number: number} = entry <- entries,
                do: :ok = Tape.append(tape, line, number - 1, [entry])
          end,
          timeout: 60_000
        )
        |> Stream.run()

        # In order, and none of them missing or there twice.
        assert Tape.read(tape) == {:ok, written}
      end

      test "entries come back equal, whatever plain data they hold", %{tape: tape} do
        data = %{tuple: {3, 1}, atom: Shifu.Plugin, date: ~D[2026-12-23], text: "改完\n了"}
        entries = [entry(1, data), entry(2, [1.5, nil, <<0, 255>>, key: :value])]

        assert Tape.append(tape, "main", 0, entries) == :ok
        assert Tape.read(tape) == {:ok, %{"main" => entries}}
      end

      test "a group that isn't next writes nothing", %{tape: tape} do
        assert Tape.append(tape, "main", 0, [entry(1, "a"), entry(2, "b")]) == :ok

        assert Tape.append(tape, "main", 0, [entry(1, "other")]) == {:error, :conflict}
        assert Tape.append(tape, "main", 1, [entry(2, "other")]) == {:error, :conflict}
        assert Tape.append(tape, "main", 5, [entry(6, "other")]) == {:error, :conflict}

        assert Tape.read(tape) == {:ok, %{"main" => [entry(1, "a"), entry(2, "b")]}}
      end

      test "only one of several writers gets a position", %{tape: tape} do
        results =
          1..20
          |> Task.async_stream(fn writer ->
            {writer, Tape.append(tape, "main", 0, [entry(1, writer), entry(2, writer)])}
          end)
          |> Enum.map(fn {:ok, result} -> result end)

        assert [{writer, :ok}] = Enum.filter(results, &match?({_writer, :ok}, &1))
        assert Enum.count(results, &match?({_writer, {:error, :conflict}}, &1)) == 19
        assert Tape.read(tape) == {:ok, %{"main" => [entry(1, writer), entry(2, writer)]}}
      end

      test "a snapshot comes back equal, the first or a later one", %{tape: tape} do
        first = %{number: 1, private: %{Shifu.Plugin => {:a, 1}}}
        second = %{first | number: 2}

        assert Tape.save_snapshot(tape, "main", first) == :ok
        assert Tape.load_snapshot(tape, "main") == {:ok, first}

        assert Tape.save_snapshot(tape, "main", second) == :ok
        assert {:ok, snapshot} = Tape.load_snapshot(tape, "main")
        assert snapshot in [first, second]

        assert Tape.read(tape) == {:ok, %{}}
      end

      test "a snapshot is found by the last number it covers", %{tape: tape} do
        early = %{number: 2, filler: String.duplicate("a", 100)}
        late = %{number: 7, filler: String.duplicate("b", 100)}

        assert Tape.append(tape, "main", 0, [entry(1, "a"), entry(2, "b")]) == :ok
        assert Tape.save_snapshot(tape, "main", early) == :ok
        more = for number <- 3..7, do: entry(number, String.duplicate("c", 500))
        assert Tape.append(tape, "main", 2, more) == :ok
        assert Tape.save_snapshot(tape, "main", late) == :ok

        assert Tape.load_snapshot(tape, "main", 7) == {:ok, late}
        assert Tape.load_snapshot(tape, "main", 6) == {:ok, early}
        assert Tape.load_snapshot(tape, "main", 2) == {:ok, early}
        assert Tape.load_snapshot(tape, "main", 1) == {:ok, nil}
      end

      test "each line has snapshots of its own", %{tape: tape} do
        main = %{number: 1, of: "main"}
        fork = %{number: 1, of: "2"}

        assert Tape.save_snapshot(tape, "main", main) == :ok
        assert Tape.load_snapshot(tape, "2") == {:ok, nil}
        assert Tape.save_snapshot(tape, "2", fork) == :ok

        assert Tape.load_snapshot(tape, "main") == {:ok, main}
        assert Tape.load_snapshot(tape, "2") == {:ok, fork}
      end

      test "a read while a line is written gives whole groups", %{tape: tape} do
        writer = Task.async(fn -> write_groups(tape, 30) end)
        assert read_until(tape, 90) == :ok
        Task.await(writer)
      end

      test "Sessions don't see each other", %{tape: tape, storage: storage} do
        other = Tape.new("s_2", storage)

        assert Tape.append(tape, "main", 0, [entry(1, "a")]) == :ok
        assert Tape.save_snapshot(tape, "main", %{number: 1}) == :ok

        assert Tape.read(other) == {:ok, %{}}
        assert Tape.load_snapshot(other, "main") == {:ok, nil}
        assert Tape.append(other, "main", 0, [entry(1, "b")]) == :ok
        assert Tape.read(tape) == {:ok, %{"main" => [entry(1, "a")]}}
      end
    end
  end

  @doc "Writes that many groups of three entries to the main line."
  @spec write_groups(Tape.t(), pos_integer()) :: :ok
  def write_groups(tape, count) do
    Enum.each(1..count, fn group ->
      last = 3 * group
      :ok = Tape.append(tape, "main", last - 3, for(n <- 2..0//-1, do: entry(last - n, "x")))
    end)
  end

  @doc "Reads until the main line has that many entries, or part of a group is there."
  @spec read_until(Tape.t(), pos_integer()) :: :ok | {:part_of_a_group, pos_integer()}
  def read_until(tape, count) do
    {:ok, lines} = Tape.read(tape)

    case length(Map.get(lines, "main", [])) do
      ^count -> :ok
      length when rem(length, 3) == 0 -> read_until(tape, count)
      length -> {:part_of_a_group, length}
    end
  end

  @doc "A custom entry as it is written with that number on the main line."
  @spec entry(Entry.line_number(), term()) :: Entry.t()
  def entry(number, data), do: entry("main", number, data)

  @doc "The same for any line."
  @spec entry(Entry.line(), Entry.line_number(), term()) :: Entry.t()
  def entry(line, number, data) do
    "note"
    |> Entry.custom_recorded(data)
    |> Entry.put_position({line, number}, ~U[2026-12-23 12:30:00Z])
  end
end
