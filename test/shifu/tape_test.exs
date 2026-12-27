defmodule Shifu.TapeTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Tape

  # Tells the test what it was asked and answers what the test wants.
  defmodule Echo do
    @behaviour Shifu.Tape

    @impl Shifu.Tape
    def append(id, expected, entries, opts), do: answer({:append, id, expected, entries}, opts)

    @impl Shifu.Tape
    def read(id, from, opts), do: answer({:read, id, from}, opts)

    @impl Shifu.Tape
    def save_snapshot(id, snapshot, opts), do: answer({:save_snapshot, id, snapshot}, opts)

    @impl Shifu.Tape
    def load_snapshot(id, opts), do: answer({:load_snapshot, id}, opts)

    defp answer(request, opts) do
      send(self(), request)
      opts[:answer]
    end
  end

  # One that reads in parts.
  defmodule Parts do
    @behaviour Shifu.Tape

    @impl Shifu.Tape
    defdelegate append(id, expected, entries, opts), to: Echo
    @impl Shifu.Tape
    defdelegate read(id, from, opts), to: Echo
    @impl Shifu.Tape
    def read_part(_id, _from, opts), do: opts[:answer]
    @impl Shifu.Tape
    defdelegate save_snapshot(id, snapshot, opts), to: Echo
    @impl Shifu.Tape
    defdelegate load_snapshot(id, opts), to: Echo
  end

  @at ~U[2026-12-23 12:30:00Z]

  defp tape(answer), do: Tape.new("s_1", {Echo, answer: answer})
  defp entry(position), do: Entry.put_position(Entry.run_finished(:done), position, @at)

  test "an adapter can be given without options" do
    assert Tape.new("s_1", Echo) == %Tape{session_id: "s_1", adapter: Echo, opts: []}
  end

  test "requests go to the adapter with the Session ID" do
    entries = [entry(3), entry(4)]

    assert Tape.append(tape(:ok), 2, entries) == :ok
    assert_received {:append, "s_1", 2, ^entries}

    assert Tape.save_snapshot(tape(:ok), %{position: 2}) == :ok
    assert_received {:save_snapshot, "s_1", %{position: 2}}

    assert Tape.load_snapshot(tape({:ok, nil})) == {:ok, nil}
    assert_received {:load_snapshot, "s_1"}

    assert Tape.read(tape({:ok, entries}), 3) == {:ok, entries}
    assert_received {:read, "s_1", 3}
  end

  test "errors of the adapter are passed on" do
    assert Tape.append(tape({:error, :conflict}), 0, [entry(1)]) == {:error, :conflict}
    assert Tape.read(tape({:error, :timeout})) == {:error, :timeout}
  end

  test "entries that are not ready to be written never reach the adapter" do
    undated = %{entry(1) | written_at: nil}
    unwritten = Entry.run_finished(:done)

    for entries <- [[unwritten], [entry(2)], [entry(1), entry(3)], [undated]] do
      assert_raise ArgumentError, fn -> Tape.append(tape(:ok), 0, entries) end
    end

    refute_received {:append, _id, _expected, _entries}
  end

  test "a gap in what the adapter returns is an error" do
    assert Tape.read(tape({:ok, [entry(1), entry(3)]})) == {:error, {:corrupt, 2}}
    assert Tape.read(tape({:ok, [entry(1)]}), 2) == {:error, {:corrupt, 2}}
  end

  test "an entry in a format nobody knows is neither read nor written" do
    for version <- [0, 2, nil] do
      newer = %{entry(2) | version: version}
      assert Tape.read(tape({:ok, [entry(1), newer]})) == {:error, {:unknown_version, 2, version}}

      assert_raise ArgumentError, ~r/position 2 has the unknown version/, fn ->
        Tape.append(tape(:ok), 0, [entry(1), newer])
      end
    end

    refute_received {:append, _id, _expected, _entries}
  end

  test "a gap is told first, because what is there may be out of place" do
    newer = %{entry(3) | version: 2}
    assert Tape.read(tape({:ok, [entry(1), newer]})) == {:error, {:corrupt, 2}}
  end

  test "the version of a custom entry is up to whoever writes it" do
    custom = "note" |> Entry.custom(1, version: 7) |> Entry.put_position(1, @at)
    assert Tape.append(tape(:ok), 0, [custom]) == :ok
    assert Tape.read(tape({:ok, [custom]})) == {:ok, [custom]}
  end

  describe "a part of a Tape" do
    defp part(answer), do: Tape.new("s_1", {Parts, answer: answer})

    test "is all of it if the adapter can't read in parts" do
      assert Tape.read_part(tape({:ok, [entry(3)]}), 3) == {:ok, [entry(3)], :done}
      assert Tape.read_part(tape({:error, :down}), 3) == {:error, :down}
    end

    test "is what the adapter answers, checked as a whole read is" do
      for more <- [:more, :done] do
        assert Tape.read_part(part({:ok, [entry(3)], more}), 3) == {:ok, [entry(3)], more}
      end

      assert Tape.read_part(part({:ok, [], :done}), 3) == {:ok, [], :done}
      assert Tape.read_part(part({:error, :down}), 3) == {:error, :down}
      assert Tape.read_part(part({:ok, [entry(4)], :done}), 3) == {:error, {:corrupt, 3}}

      newer = %{entry(3) | version: 2}

      assert Tape.read_part(part({:ok, [newer], :more}), 3) ==
               {:error, {:unknown_version, 3, 2}}
    end

    test "with more to come can't be empty" do
      assert Tape.read_part(part({:ok, [], :more}), 3) == {:error, {:empty_part, 3}}
    end
  end
end
