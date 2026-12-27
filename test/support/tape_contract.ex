defmodule Shifu.TapeContract do
  @moduledoc """
  What every Tape adapter must do.

  A test module uses it and has a `setup` that returns `storage: spec`, with
  storage that is empty for each test.
  """

  alias Shifu.Entry

  defmacro __using__(_opts) do
    quote do
      import Shifu.TapeContract, only: [entry: 2]

      alias Shifu.Tape

      setup %{storage: storage} do
        %{tape: Tape.new("s_1", storage)}
      end

      test "a new Tape is empty", %{tape: tape} do
        assert Tape.read(tape) == {:ok, []}
        assert Tape.load_snapshot(tape) == {:ok, nil}
      end

      test "groups are read back in order, from any position", %{tape: tape} do
        [first, second, third] = entries = [entry(1, "a"), entry(2, "b"), entry(3, "c")]

        assert Tape.append(tape, 0, [first, second]) == :ok
        assert Tape.append(tape, 2, [third]) == :ok

        assert Tape.read(tape) == {:ok, entries}
        assert Tape.read(tape, 2) == {:ok, [second, third]}
        assert Tape.read(tape, 4) == {:ok, []}
      end

      test "entries come back equal, whatever plain data they hold", %{tape: tape} do
        data = %{tuple: {3, 1}, atom: Shifu.Plugin, date: ~D[2026-12-23], text: "改完\n了"}
        entries = [entry(1, data), entry(2, [1.5, nil, <<0, 255>>, key: :value])]

        assert Tape.append(tape, 0, entries) == :ok
        assert Tape.read(tape) == {:ok, entries}
      end

      test "a group that isn't next writes nothing", %{tape: tape} do
        assert Tape.append(tape, 0, [entry(1, "a"), entry(2, "b")]) == :ok

        assert Tape.append(tape, 0, [entry(1, "other")]) == {:error, :conflict}
        assert Tape.append(tape, 1, [entry(2, "other")]) == {:error, :conflict}
        assert Tape.append(tape, 5, [entry(6, "other")]) == {:error, :conflict}

        assert Tape.read(tape) == {:ok, [entry(1, "a"), entry(2, "b")]}
      end

      test "only one of several writers gets a position", %{tape: tape} do
        results =
          1..20
          |> Task.async_stream(fn writer ->
            {writer, Tape.append(tape, 0, [entry(1, writer), entry(2, writer)])}
          end)
          |> Enum.map(fn {:ok, result} -> result end)

        assert [{writer, :ok}] = Enum.filter(results, &match?({_writer, :ok}, &1))
        assert Enum.count(results, &match?({_writer, {:error, :conflict}}, &1)) == 19
        assert Tape.read(tape) == {:ok, [entry(1, writer), entry(2, writer)]}
      end

      test "a snapshot comes back equal, the first or a later one", %{tape: tape} do
        first = %{position: 1, private: %{Shifu.Plugin => {:a, 1}}}
        second = %{first | position: 2}

        assert Tape.save_snapshot(tape, first) == :ok
        assert Tape.load_snapshot(tape) == {:ok, first}

        assert Tape.save_snapshot(tape, second) == :ok
        assert {:ok, snapshot} = Tape.load_snapshot(tape)
        assert snapshot in [first, second]

        assert Tape.read(tape) == {:ok, []}
      end

      test "a snapshot is found by the last position it covers", %{tape: tape} do
        early = %{position: 2, filler: String.duplicate("a", 100)}
        late = %{position: 7, filler: String.duplicate("b", 100)}

        assert Tape.append(tape, 0, [entry(1, "a"), entry(2, "b")]) == :ok
        assert Tape.save_snapshot(tape, early) == :ok
        more = for position <- 3..7, do: entry(position, String.duplicate("c", 500))
        assert Tape.append(tape, 2, more) == :ok
        assert Tape.save_snapshot(tape, late) == :ok

        assert Tape.load_snapshot(tape, 7) == {:ok, late}
        assert Tape.load_snapshot(tape, 6) == {:ok, early}
        assert Tape.load_snapshot(tape, 2) == {:ok, early}
        assert Tape.load_snapshot(tape, 1) == {:ok, nil}
      end

      test "Sessions don't see each other", %{tape: tape, storage: storage} do
        other = Tape.new("s_2", storage)

        assert Tape.append(tape, 0, [entry(1, "a")]) == :ok
        assert Tape.save_snapshot(tape, %{position: 1}) == :ok

        assert Tape.read(other) == {:ok, []}
        assert Tape.load_snapshot(other) == {:ok, nil}
        assert Tape.append(other, 0, [entry(1, "b")]) == :ok
        assert Tape.read(tape) == {:ok, [entry(1, "a")]}
      end
    end
  end

  @doc "A custom entry as it is written at `position`."
  @spec entry(Entry.position(), term()) :: Entry.t()
  def entry(position, data) do
    "note"
    |> Entry.custom(data)
    |> Entry.put_position(position, ~U[2026-12-23 12:30:00Z])
  end
end
