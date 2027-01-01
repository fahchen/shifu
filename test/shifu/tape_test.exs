defmodule Shifu.TapeTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Tape

  # Tells the test what it was asked and answers what the test wants.
  defmodule Echo do
    @behaviour Shifu.Tape

    @impl Shifu.Tape
    def append(id, line, expected, entries, opts),
      do: answer({:append, id, line, expected, entries}, opts)

    @impl Shifu.Tape
    def read(id, seen, opts), do: answer({:read, id, seen}, opts)

    @impl Shifu.Tape
    def save_snapshot(id, line, snapshot, opts),
      do: answer({:save_snapshot, id, line, snapshot}, opts)

    @impl Shifu.Tape
    def load_snapshot(id, line, at_most, opts),
      do: answer({:load_snapshot, id, line, at_most}, opts)

    defp answer(request, opts) do
      send(self(), request)
      opts[:answer]
    end
  end

  @at ~U[2026-12-23 12:30:00Z]

  defp tape(answer), do: Tape.new("s_1", {Echo, answer: answer})

  defp entry(line \\ "main", number),
    do: Entry.put_position(Entry.run_finished({"main", 1}, :completed), {line, number}, @at)

  test "an adapter can be given without options" do
    assert Tape.new("s_1", Echo) == %Tape{session_id: "s_1", adapter: Echo, opts: []}
  end

  test "requests go to the adapter with the Session ID and the line" do
    entries = [entry("2", 3), entry("2", 4)]

    assert Tape.append(tape(:ok), "2", 2, entries) == :ok
    assert_received {:append, "s_1", "2", 2, ^entries}

    assert Tape.save_snapshot(tape(:ok), "2", %{number: 2}) == :ok
    assert_received {:save_snapshot, "s_1", "2", %{number: 2}}

    assert Tape.load_snapshot(tape({:ok, nil}), "2") == {:ok, nil}
    assert_received {:load_snapshot, "s_1", "2", nil}

    assert Tape.load_snapshot(tape({:ok, nil}), "2", 7) == {:ok, nil}
    assert_received {:load_snapshot, "s_1", "2", 7}

    lines = %{"2" => entries, "main" => [entry(1)]}
    assert Tape.read(tape({:ok, lines}), %{"2" => 2}) == {:ok, lines}
    assert_received {:read, "s_1", %{"2" => 2}}

    assert Tape.read(tape({:ok, %{}})) == {:ok, %{}}
    assert_received {:read, "s_1", seen} when seen == %{}
  end

  test "a line that the adapter has nothing of isn't there" do
    lines = %{"main" => [entry(3)], "2" => []}
    assert Tape.read(tape({:ok, lines}), %{"main" => 2}) == {:ok, %{"main" => [entry(3)]}}
  end

  test "errors of the adapter are passed on" do
    assert Tape.append(tape({:error, :conflict}), "main", 0, [entry(1)]) == {:error, :conflict}
    assert Tape.read(tape({:error, :timeout})) == {:error, :timeout}
  end

  test "entries that are not ready to be written never reach the adapter" do
    undated = %{entry(1) | written_at: nil}
    unwritten = Entry.run_finished({"main", 1}, :completed)

    for entries <- [
          [unwritten],
          [entry(2)],
          [entry(1), entry(3)],
          [undated],
          [entry(1), entry("2", 2)]
        ] do
      assert_raise ArgumentError, fn -> Tape.append(tape(:ok), "main", 0, entries) end
    end

    assert_raise ArgumentError, ~r/after {"2", 4} have none that is written at {"2", 5}/, fn ->
      Tape.append(tape(:ok), "2", 4, [entry(5)])
    end

    refute_received {:append, _id, _line, _expected, _entries}
  end

  test "a gap in what the adapter returns is an error, in any line" do
    gap = {:ok, %{"main" => [entry(1), entry(3)]}}
    assert Tape.read(tape(gap)) == {:error, {:corrupt, {"main", 2}}}

    early = {:ok, %{"main" => [entry(1)]}}
    assert Tape.read(tape(early), %{"main" => 1}) == {:error, {:corrupt, {"main", 2}}}

    fork = {:ok, %{"main" => [entry(1)], "2" => [entry("2", 2)]}}
    assert Tape.read(tape(fork)) == {:error, {:corrupt, {"2", 1}}}
    assert Tape.read(tape(fork), %{"2" => 1}) == fork
  end

  test "an entry that the adapter returns for another line is an error" do
    mixed = {:ok, %{"main" => [entry(1), entry("2", 2)]}}
    assert Tape.read(tape(mixed)) == {:error, {:corrupt, {"main", 2}}}
  end

  test "an entry in a format nobody knows is neither read nor written" do
    for version <- [0, 1, 3, nil] do
      newer = %{entry(2) | version: version}

      assert Tape.read(tape({:ok, %{"main" => [entry(1), newer]}})) ==
               {:error, {:unknown_version, {"main", 2}, version}}

      assert_raise ArgumentError, ~r/at {"main", 2} has the unknown version/, fn ->
        Tape.append(tape(:ok), "main", 0, [entry(1), newer])
      end
    end

    refute_received {:append, _id, _line, _expected, _entries}
  end

  test "nor is one whose data has other fields than its type" do
    other = update_in(entry(2).data, &Map.delete(&1, :reason))

    assert Tape.read(tape({:ok, %{"main" => [entry(1), other]}})) ==
             {:error, {:unknown_version, {"main", 2}, 2}}
  end

  test "a gap is told first, because what is there may be out of place" do
    newer = %{entry(3) | version: 3}

    assert Tape.read(tape({:ok, %{"main" => [entry(1), newer]}})) ==
             {:error, {:corrupt, {"main", 2}}}
  end

  test "the version of a custom entry is up to whoever writes it" do
    custom =
      "note" |> Entry.custom_recorded(1, version: 7) |> Entry.put_position({"main", 1}, @at)

    assert Tape.append(tape(:ok), "main", 0, [custom]) == :ok
    assert Tape.read(tape({:ok, %{"main" => [custom]}})) == {:ok, %{"main" => [custom]}}
  end
end
