defmodule Shifu.LinesTest do
  @moduledoc "One Tape with several lines: what they are to each other, and the Session of each."

  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.LinesTape
  alias Shifu.Tape
  alias Shifu.Tape.Memory

  @at ~U[2026-12-23 12:30:00.000000Z]
  @start {"main", 0}

  # Notes what it is shown.
  defmodule Notes do
    use Shifu.Plugin

    alias Shifu.Entry
    alias Shifu.Plugin

    @impl Shifu.Plugin
    def apply_entry(session, entry) do
      seen = [Entry.position(entry) | Map.get(session.private, :seen, [])]
      Plugin.put_private(session, :seen, seen)
    end
  end

  # A `Memory` that keeps every snapshot, as `Jsonl` does, and counts the reads.
  defmodule Keeping do
    @behaviour Shifu.Tape

    @impl Shifu.Tape
    def append(id, line, expected, entries, opts),
      do: Memory.append(id, line, expected, entries, memory(opts))

    @impl Shifu.Tape
    def read(id, seen, opts) do
      :counters.add(opts[:reads], 1, 1)
      Memory.read(id, seen, memory(opts))
    end

    @impl Shifu.Tape
    def save_snapshot(_id, "main", snapshot, opts),
      do: Agent.update(opts[:kept], &[snapshot | &1])

    @impl Shifu.Tape
    def load_snapshot(_id, "main", at_most, opts) do
      early? = &(at_most == nil or &1.number <= at_most)
      {:ok, Agent.get(opts[:kept], &Enum.find(&1, early?))}
    end

    defp memory(opts), do: Keyword.take(opts, [:server])
  end

  # Keeps each Run open.
  defmodule Waits do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def propose(_session), do: {:wait, :ever}
  end

  # Proposes what only the kernel writes, once.
  defmodule Forger do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, opts), do: %{private: %{entry: opts[:entry]}}

    @impl Shifu.Plugin
    def propose(%{run: nil}), do: :pass
    def propose(session), do: {:ok, [session.private.entry]}
  end

  defp note(data \\ nil), do: Entry.custom_recorded("n", data)
  defp fork_call, do: Entry.fork_requested(%{text: "go", from: nil}, source: {:app, "f"})
  defp main(range), do: for(number <- range, do: {"main", number})

  # Entries at positions, each a second after the one before.
  defp written(entries) do
    for {{position, entry}, second} <- Enum.with_index(entries),
        do: Entry.put_position(entry, position, DateTime.add(@at, second))
  end

  defp by_line(entries), do: Enum.group_by(entries, & &1.line)
  defp all(entries), do: Lines.add_all(%Lines{}, entries)
  defp positions(entries), do: Enum.map(entries, &Entry.position/1)

  # Two forks of the main line, opened by one answer. Each goes on from the entry after
  # both calls, so it cancels them for itself.
  defp table do
    add = fn tape, entry -> LinesTape.add(tape, "main", entry) end

    list = %{plugins: [{Waits, []}], tools: %{}, forks: %{}, given: nil}
    tape = add.(LinesTape.new(), Entry.plugins_changed(list))

    tape = Enum.reduce(2..16, tape, fn number, tape -> add.(tape, note(number)) end)

    tape =
      tape
      |> add.(Entry.run_started(:model, true))
      |> add.(Entry.input_received("m1", "look up two things"))
      |> add.(Entry.call_requested("model", %{}))
      |> add.(Entry.call_finished({"main", 19}, :ok, "both at once"))
      |> add.(fork_call())
      |> add.(fork_call())
      |> LinesTape.go_on("21", {"main", 22})
      |> LinesTape.go_on("22", {"main", 22})
      |> LinesTape.add("21", Entry.run_started(:model, true))
      |> LinesTape.add("22", Entry.run_started(:model, true))
      |> LinesTape.add("21", Entry.input_received({:shifu_fork, {"main", 21}}, "the first"))
      |> LinesTape.add("22", Entry.input_received({:shifu_fork, {"main", 22}}, "the second"))

    tape =
      Enum.reduce(1..15, tape, fn step, tape ->
        LinesTape.add(tape, if(rem(step, 2) == 1, do: "21", else: "22"), note(step))
      end)

    tape
    |> LinesTape.add("21", Entry.run_finished({"21", 5}, :completed))
    |> LinesTape.add("21", Entry.fork_reported("21", :ok, "found it", calls: [{"main", 21}]))
    |> add.(Entry.call_finished({"main", 21}, :ok, "found it"))
  end

  describe "the name of a fork" do
    test "is where its call is, and tells the line that is on" do
      for {call, fork, opened_at} <- [
            {{"main", 5}, "5", 5},
            {{"5", 2}, "5/2", 5},
            {{"5/2", 13}, "5/2/13", 5}
          ] do
        assert Lines.child(call) == fork
        assert Lines.parent(fork) == elem(call, 0)
        assert Lines.opened_at(fork) == opened_at
      end

      assert Lines.main() == "main"
    end
  end

  describe "the numbers of a line" do
    test "go on from its last one" do
      lines = all(written([{{"main", 1}, note()}, {{"main", 2}, note()}, {{"2", 1}, note()}]))

      assert Lines.last(lines, "main") == 2
      assert Lines.last(lines, "2") == 1
      assert Lines.last(lines, "9") == 0
      assert Lines.tip(lines, "main") == {"main", 2}
      assert Lines.tip(lines, "9") == {"9", 0}
    end

    test "have no gap" do
      lines = all(written([{{"main", 1}, note()}]))

      for number <- [1, 3] do
        [entry] = written([{{"main", number}, note()}])

        assert_raise ArgumentError, ~r/entry 2 of the line "main", got: #{number}/, fn ->
          Lines.add(lines, entry)
        end
      end
    end
  end

  describe "the order of several lines" do
    defp shift(entries, line, seconds) do
      Enum.map(entries, fn
        %{line: ^line} = entry -> %{entry | written_at: DateTime.add(entry.written_at, seconds)}
        other -> other
      end)
    end

    defp merged(entries, earlier \\ %Lines{}) do
      {:ok, merged} = Lines.merge(earlier, by_line(entries))
      positions(merged)
    end

    test "is that of the time they were written" do
      entries =
        written([
          {{"main", 1}, note()},
          {{"main", 2}, fork_call()},
          {{"2", 1}, Entry.fork_started({"main", 1})},
          {{"main", 3}, note()},
          {{"2", 2}, note()},
          {{"main", 4}, note()}
        ])

      assert merged(entries) == positions(entries)
      assert Lines.merge(%Lines{}, %{}) == {:ok, []}
      assert Lines.merge(%Lines{}, %{"main" => []}) == {:ok, []}
    end

    test "has a line after what it goes on from, whatever the time says" do
      entries =
        written([
          {{"main", 1}, note()},
          {{"main", 2}, fork_call()},
          {{"2", 1}, Entry.fork_started({"main", 2})},
          {{"2", 2}, fork_call()},
          {{"2/2", 1}, Entry.fork_started({"2", 2})},
          {{"main", 3}, note()}
        ])

      # The clock was an hour off.
      early = entries |> shift("2", -3_600) |> shift("2/2", -7_200)

      assert merged(early) == [
               {"main", 1},
               {"main", 2},
               {"2", 1},
               {"2", 2},
               {"2/2", 1},
               {"main", 3}
             ]
    end

    test "has a rewind after what it takes over from another line" do
      entries =
        written([
          {{"main", 1}, fork_call()},
          {{"main", 2}, Entry.thread_rewound({"1", 2}, "r1")},
          {{"main", 3}, note()},
          {{"1", 1}, Entry.fork_started({"main", 0})},
          {{"1", 2}, note()},
          {{"1", 3}, note()}
        ])

      assert merged(entries) == [
               {"main", 1},
               {"1", 1},
               {"1", 2},
               {"main", 2},
               {"main", 3},
               {"1", 3}
             ]
    end

    # The main line, and forks from it whose clock was so early that all of them wait.
    defp waiting_forks(count) do
      main = written(for number <- 1..count, do: {{"main", number}, note()})
      early = DateTime.add(@at, -3_600)

      forks =
        for number <- 1..count, own <- 1..2 do
          entry = if own == 1, do: Entry.fork_started({"main", number}), else: note()
          Entry.put_position(entry, {"#{number}", own}, early)
        end

      by_line(main ++ forks)
    end

    test "has each of many forks right after what it waits for" do
      {:ok, merged} = Lines.merge(%Lines{}, waiting_forks(300))

      assert positions(merged) ==
               for(
                 number <- 1..300,
                 at <- [{"main", number}, {"#{number}", 1}, {"#{number}", 2}],
                 do: at
               )
    end

    test "has forks that wait for the same entry after that, in the order of their names" do
      entries =
        written([
          {{"main", 1}, note()},
          {{"main", 2}, note()},
          {{"main", 3}, note()}
        ])

      forks =
        for line <- ["9", "8", "7"],
            do: Entry.put_position(Entry.fork_started({"main", 2}), {line, 1}, @at)

      assert merged(entries ++ forks) ==
               main(1..2) ++ for(line <- ["7", "8", "9"], do: {line, 1}) ++ main(3..3)
    end

    # Each fork is looked at when what it waits for is there, not at each entry before.
    test "takes no more work for each fork the more there are" do
      [few, many] = for count <- [500, 2_000], do: work(waiting_forks(count))
      # With four times as many it would be sixteen times as much.
      assert many < 8 * few
    end

    # In reductions, which don't depend on what else the machine does.
    defp work(lines) do
      task =
        Task.async(fn ->
          {:reductions, before} = Process.info(self(), :reductions)
          {:ok, _merged} = Lines.merge(%Lines{}, lines)
          {:reductions, later} = Process.info(self(), :reductions)
          later - before
        end)

      Task.await(task)
    end

    test "keeps that of each line, also if its clock went back" do
      entries = written(for number <- 1..5, do: {{"main", number}, note()})
      back = Enum.map(entries, &%{&1 | written_at: DateTime.add(@at, -&1.number)})
      assert merged(back) == main(1..5)
    end

    test "goes on after what is known already" do
      entries =
        written([
          {{"main", 1}, note()},
          {{"main", 2}, fork_call()},
          {{"2", 1}, Entry.fork_started({"main", 2})},
          {{"main", 3}, note()}
        ])

      {earlier, later} = Enum.split(entries, 2)
      assert merged(later, all(earlier)) == positions(later)

      # Which it needs.
      fork = later |> by_line() |> Map.take(["2"])
      assert Lines.merge(%Lines{}, fork) == {:error, {:corrupt, {"2", 1}}}
    end

    test "is none if something goes on from what isn't there" do
      for {positions, corrupt} <- [
            # A position after the last one, of its own or of another line.
            {[{{"main", 1}, note()}, {{"2", 1}, Entry.fork_started({"main", 2})}], {"2", 1}},
            {[{{"main", 1}, note()}, {{"main", 2}, Entry.thread_rewound({"main", 2}, nil)}],
             {"main", 2}},
            {[{{"main", 1}, Entry.thread_rewound({"7", 1}, nil)}], {"main", 1}}
          ] do
        assert Lines.merge(%Lines{}, by_line(written(positions))) == {:error, {:corrupt, corrupt}}
      end

      # Two that wait for each other.
      circle =
        written([
          {{"2", 1}, Entry.fork_started({"3", 1})},
          {{"3", 1}, Entry.fork_started({"2", 1})}
        ])

      assert {:error, {:corrupt, {line, 1}}} = Lines.merge(%Lines{}, by_line(circle))
      assert line in ["2", "3"]
    end
  end

  describe "a path" do
    # 1 to 4 on the main line, which then goes on from 2, and a fork from there.
    setup do
      entries =
        written([
          {{"main", 1}, note()},
          {{"main", 2}, note()},
          {{"main", 3}, note()},
          {{"main", 4}, fork_call()},
          {{"4", 1}, Entry.fork_started({"main", 3})},
          {{"4", 2}, note()},
          {{"main", 5}, Entry.thread_rewound({"main", 2}, "r1")},
          {{"main", 6}, note()},
          {{"4", 3}, Entry.thread_rewound({"4", 1}, "r2")},
          {{"main", 7}, Entry.thread_rewound({"4", 2}, "r3")}
        ])

      %{lines: all(entries)}
    end

    test "goes back from its last entry, over every line it goes on from", %{lines: lines} do
      assert Lines.path(lines, {"main", 4}) == [{"main", 1, 4}]
      assert Lines.path(lines, {"main", 6}) == [{"main", 1, 2}, {"main", 5, 6}]
      assert Lines.path(lines, {"4", 2}) == [{"main", 1, 3}, {"4", 1, 2}]
      assert Lines.path(lines, {"4", 3}) == [{"main", 1, 3}, {"4", 1, 1}, {"4", 3, 3}]
      assert Lines.path(lines, {"main", 7}) == [{"main", 1, 3}, {"4", 1, 2}, {"main", 7, 7}]
      assert Lines.path(lines, @start) == []
    end

    test "starts blank after a rewind to the start" do
      lines =
        all(written([{{"main", 1}, note()}, {{"main", 2}, Entry.thread_rewound(@start, 1)}]))

      assert Lines.path(lines, {"main", 2}) == [{"main", 2, 2}]
      assert Lines.on_path?(lines, {"main", 2}, @start)
      refute Lines.on_path?(lines, {"main", 2}, {"main", 1})
    end

    test "has some positions and not others", %{lines: lines} do
      for {tip, on, off} <- [
            {{"main", 6}, [@start, {"main", 2}, {"main", 5}, {"main", 6}],
             [{"main", 3}, {"main", 4}, {"main", 7}, {"4", 1}]},
            {{"4", 3}, [@start, {"main", 3}, {"4", 1}, {"4", 3}], [{"main", 4}, {"4", 2}]},
            {@start, [@start], [{"main", 1}]}
          ] do
        for position <- on, do: assert(Lines.on_path?(lines, tip, position))
        for position <- off, do: refute(Lines.on_path?(lines, tip, position))
      end
    end

    test "is one that a line was on, though it may have left it", %{lines: lines} do
      for position <- [@start, {"main", 3}, {"main", 7}, {"4", 1}, {"4", 2}],
          do: assert(Lines.been_at?(lines, "main", position))

      for position <- [{"main", 8}, {"4", 3}, {"4", 0}, {"9", 1}],
          do: refute(Lines.been_at?(lines, "main", position))

      for position <- [@start, {"main", 3}, {"4", 2}, {"4", 3}],
          do: assert(Lines.been_at?(lines, "4", position))

      # The call that opened it is after what it goes on from.
      for position <- [{"main", 4}, {"main", 5}, {"4", 4}, {"4", 0}],
          do: refute(Lines.been_at?(lines, "4", position))

      refute Lines.been_at?(lines, "9", {"main", 1})
      assert Lines.been_at?(lines, "9", @start)
    end

    test "has something in common with another one", %{lines: lines} do
      common = fn one, other, line ->
        Lines.common(Lines.path(lines, one), Lines.path(lines, other), line)
      end

      assert common.({"main", 4}, {"main", 6}, "main") == 2
      assert common.({"4", 3}, {"main", 7}, "main") == 3
      assert common.({"4", 3}, {"main", 7}, "4") == 1
      assert common.({"main", 6}, {"main", 7}, "4") == 0
      assert common.(@start, {"main", 7}, "main") == 0
    end
  end

  describe "a fork" do
    defp said(line, entries),
      do: entries |> Enum.with_index(1) |> Enum.map(fn {entry, n} -> {{line, n}, entry} end)

    defp asks(call), do: Entry.input_received({:shifu_fork, call}, "go on", source: "parent")

    test "runs until it has reported, and again once it has something to do" do
      own = [
        Entry.fork_started(@start),
        Entry.fork_reported("1", :ok, "a", calls: [{"main", 1}]),
        Entry.run_started(:model, true),
        asks({"main", 2}),
        asks({"main", 3}),
        Entry.fork_reported("1", :ok, "b", calls: [{"main", 2}, {"main", 3}]),
        Entry.run_started(:model, true),
        Entry.fork_closed(:closed)
      ]

      requested = Entry.fork_requested(%{text: "a", from: nil, timeout: 7}, [])
      entries = written([{{"main", 1}, requested} | said("1", own)])

      assert [
               {:requested, []},
               {:running, [{"main", 1}]},
               {:idle, []},
               {:running, []},
               {:running, [{"main", 2}]},
               {:running, [{"main", 2}, {"main", 3}]},
               {:idle, []},
               {:running, []},
               {:closed, []}
             ] ==
               for(
                 count <- 1..length(entries),
                 lines = entries |> Enum.take(count) |> all(),
                 do: {Lines.how(lines, "1"), Lines.asked(lines, "1")}
               )

      assert Lines.limit(all(entries), "1") == 7
      assert Lines.how(all(entries), "9") == nil
    end

    test "is closed with the one it is below" do
      entries =
        written([
          {{"main", 1}, fork_call()},
          {{"1", 1}, Entry.fork_started(@start)},
          {{"1", 2}, fork_call()},
          {{"1/2", 1}, Entry.fork_started({"1", 1})},
          {{"main", 2}, fork_call()},
          {{"1", 3}, Entry.fork_closed(:rewound, [{"main", 1}])}
        ])

      before = entries |> Enum.drop(-1) |> all()
      assert Enum.sort(Lines.open_forks(before)) == ["1", "1/2", "2"]
      assert Enum.sort(Lines.open_forks(before, "main")) == ["1", "2"]
      assert Lines.running?(before, "1")

      lines = all(entries)
      assert Lines.open_forks(lines) == ["2"]
      assert Lines.how(lines, "1/2") == :closed
      refute Lines.running?(lines, "main")
      refute Lines.running?(lines, "1")
    end

    test "that never wrote anything is closed once its call has an outcome" do
      entries =
        written([
          {{"main", 1}, fork_call()},
          {{"main", 2}, Entry.call_finished({"main", 1}, :cancelled, nil)}
        ])

      assert entries |> all() |> Lines.how("1") == :closed
    end

    test "is closed if its call says that it never opened, whatever else there is of it" do
      never = Entry.call_finished({"main", 1}, :cancelled, nil, %{opened: false})
      opened = said("1", [Entry.fork_started(@start), Entry.run_started(:model, true)])
      call = {{"main", 1}, fork_call()}

      for entries <- [
            [call, {{"main", 2}, never} | opened],
            [call | opened] ++ [{{"main", 2}, never}]
          ] do
        lines = entries |> written() |> all()
        assert Lines.how(lines, "1") == :closed
        assert Lines.open_forks(lines) == []
      end
    end

    # A call that ends as its line is closed doesn't say which fork it was for.
    test "has nothing to be taken once the call that it reports for has ended" do
      opened = [{{"main", 1}, fork_call()}, {{"1", 1}, Entry.fork_started({"main", 1})}]
      ended = {{"main", 2}, Entry.call_finished({"main", 1}, :cancelled, nil)}
      reported = {{"1", 2}, Entry.fork_reported("1", :cancelled, nil, calls: [{"main", 1}])}
      untaken? = &([opened, &1] |> Enum.concat() |> written() |> all() |> Lines.untaken?("main"))

      assert untaken?.([reported])
      refute untaken?.([ended, reported])
      refute untaken?.([reported, ended])
    end

    test "keeps a closed fork closed when its call ends after it" do
      opened = [{{"main", 1}, fork_call()}, {{"1", 1}, Entry.fork_started({"main", 1})}]
      closed = {{"1", 2}, Entry.fork_closed(:closed)}
      ended = {{"main", 2}, Entry.call_finished({"main", 1}, :cancelled, nil)}

      for order <- [[closed, ended], [ended, closed]] do
        lines = [opened, order] |> Enum.concat() |> written() |> all()
        assert Lines.how(lines, "1") == :closed
        assert lines.forks["1"].ended == []
        refute Lines.untaken?(lines, "main")
      end
    end

    test "keeps what one further below reports for a call, in whatever order the lines are read" do
      opened =
        for {line, above, number} <- [{"1", "main", 1}, {"1/2", "1", 2}, {"1/2/2", "1/2", 2}],
            entry <- [
              {{above, number}, fork_call()},
              {{line, 1}, Entry.fork_started({above, number})}
            ],
            do: entry

      call = {"1/2", 2}
      reported = {{"1/2/2", 2}, Entry.fork_reported("1/2/2", :ok, "a", calls: [call])}
      ended = {{"1/2", 3}, Entry.call_finished(call, :ok, "a")}
      closed = {{"1", 3}, Entry.fork_closed(:closed)}

      [one, other] =
        for order <- [[reported, closed, ended], [reported, ended, closed]],
            do: [opened, order] |> Enum.concat() |> written() |> all()

      assert one == other
      assert one.forks["1/2/2"].ended == []
    end

    test "knows which below it are open, the lowest first, and the calls that wait for them" do
      opened =
        for {line, above, number} <- [{"1", "main", 1}, {"1/2", "1", 2}, {"1/2/2", "1/2", 2}],
            entry <- [
              {{above, number}, fork_call()},
              {{line, 1}, Entry.fork_started({above, number})}
            ],
            do: entry

      # It has nothing on the Tape yet.
      requested = {{"1", 3}, fork_call()}
      lines = &([opened, &1] |> Enum.concat() |> written() |> all())

      assert Lines.open_below(lines.([requested]), "1") == ["1/2/2", "1/2"]
      assert Lines.waiting(lines.([]), "1/2/2") == [{"1/2", 2}]

      ended = {{"1/2", 3}, Entry.call_finished({"1/2", 2}, :cancelled, nil)}
      assert Lines.waiting(lines.([ended]), "1/2/2") == []
      closed = {{"1/2/2", 2}, Entry.fork_closed(:closed)}
      assert Lines.open_below(lines.([closed]), "1") == ["1/2"]
    end

    test "has nothing to be taken from one below it if the one in between is closed" do
      opened =
        for {line, above} <- [{"1", "main"}, {"1/2", "1"}, {"1/2/2", "1/2"}],
            number = if(above == "main", do: 1, else: 2),
            entry <- [
              {{above, number}, fork_call()},
              {{line, 1}, Entry.fork_started({above, number})}
            ],
            do: entry

      closed = {{"1/2", 3}, Entry.fork_closed(:closed)}
      reported = {{"1/2/2", 2}, Entry.fork_reported("1/2/2", :ok, "a")}
      lines = &([opened, &1] |> Enum.concat() |> written() |> all())

      assert Lines.untaken?(lines.([reported]), "1")
      refute Lines.untaken?(lines.([closed, reported]), "1")
      assert [%{fork: "1/2/2"}] = Lines.reports(lines.([reported]), "1/2")
      assert Lines.reports(lines.([closed, reported]), "1/2") == []
    end

    test "has what it reports taken once by the line above" do
      reports = fn entries -> entries |> all() |> Lines.reports("main") end

      entries =
        written(
          [{{"main", 1}, fork_call()}] ++
            said("1", [
              Entry.fork_started(@start),
              asks({"main", 2}),
              Entry.fork_reported("1", :ok, "a", calls: [{"main", 1}, {"main", 2}]),
              Entry.fork_reported("1", :ok, "b"),
              asks({"main", 5}),
              Entry.fork_closed({:failed, "broken"}, [{"main", 5}])
            ]) ++
            [
              {{"main", 2}, Entry.call_finished({"main", 1}, :ok, "a")},
              {{"main", 3}, Entry.call_finished({"main", 2}, :ok, "a")},
              {{"main", 4}, Entry.fork_reported("1", :ok, "b", at: {"1", 4})},
              {{"main", 5}, Entry.call_finished({"main", 5}, :error, "broken")}
            ]
        )

      assert [
               %{number: 3, calls: [{"main", 1}, {"main", 2}], outcome: {:ok, "a", %{}}},
               %{number: 4, calls: [], outcome: {:ok, "b", %{}}},
               %{number: 6, calls: [{"main", 5}], outcome: {:error, "broken", %{}}}
             ] = entries |> Enum.take(7) |> reports.()

      assert [%{calls: [{"main", 2}]} | _others] = entries |> Enum.take(8) |> reports.()
      assert [%{number: 4}, %{number: 6}] = entries |> Enum.take(9) |> reports.()
      assert [%{number: 6}] = entries |> Enum.take(10) |> reports.()
      assert reports.(entries) == []
    end
  end

  test "the neighbour of a line on the way to another one" do
    way = fn line -> Enum.map(["main", "2", "2/3", "2/3/4", "5"], &Lines.toward(line, &1)) end
    assert way.("main") == [nil, "2", "2", "2", "5"]
    assert way.("2") == ["main", nil, "2/3", "2/3", "main"]
    assert way.("2/3") == ["2", "2", nil, "2/3/4", "2"]
    assert way.("22") == List.duplicate("main", 5)
  end

  test "what the application has sent to a fork is known by its ID" do
    lines =
      all(
        written([
          {{"main", 1}, Entry.input_received("a", "hi")},
          {{"main", 2}, fork_call()},
          {{"2", 1}, Entry.fork_started(@start)},
          {{"2", 2}, Entry.input_received("b", "hi")}
        ])
      )

    assert Lines.sent?(lines, "2", Entry.input_received("b", "something else"))
    refute Lines.sent?(lines, "2", Entry.input_received("a", "hi"))
    refute Lines.sent?(lines, "2", Entry.stop_requested(:run, "b"))
    # Not to another one, and what has no ID is never known.
    refute Lines.sent?(lines, "3", Entry.input_received("b", "hi"))
    refute Lines.sent?(lines, "2", Entry.input_received(nil, "hi"))
  end

  defp initial(id, line \\ "main") do
    {:ok, config} = Config.new([Notes])
    state = State.new(config, id, %{Notes => %{}})
    put_in(state.session.line, line)
  end

  # The state once the plugin has seen everything, and up to which number of the main line
  # a snapshot has saved that, 0 without one.
  defp load(tape, initial, to \\ nil) do
    {:ok, state, steps, last} = Storage.load(tape, initial, to)
    {:ok, draft} = state |> Draft.new(@at, &Callback.call/4) |> Draft.catch_up(steps)
    assert draft.state.session.number == last
    {Lines.last(state.lines, "main"), draft.state}
  end

  defp seen(state), do: Enum.reverse(Map.get(state.session.private[Notes], :seen, []))

  defp write(tape, entries) do
    for {line, entries} <- by_line(entries), do: :ok = Tape.append(tape, line, 0, entries)
    tape
  end

  defp memory(server, id, entries), do: write(Tape.new(id, {Memory, server: server}), entries)

  test "each of three lines on a Tape has a Session of its own", context do
    tape = memory(start_supervised!(Memory, id: :lines), context.id, LinesTape.entries(table()))

    {0, main} = load(tape, initial(context.id))
    assert %{run: %{id: {"main", 17}}, line: "main", number: 23} = main.session

    assert %{{"main", 21} => %{outcome: :ok}, {"main", 22} => %{outcome: nil}} =
             main.session.calls

    assert seen(main) == main(1..23)

    assert %{{:input_received, "m1"} => {"main", 18}} = main.session.ids

    {0, first} = load(tape, initial(context.id, "21"))
    assert %{run: nil, line: "21", number: 16, calls: calls} = first.session
    assert calls == %{}
    assert seen(first) == main(1..22) ++ for(number <- 1..16, do: {"21", number})

    {0, second} = load(tape, initial(context.id, "22"))
    assert %{run: %{id: {"22", 5}}, number: 13, calls: calls} = second.session
    assert calls == %{}
    assert seen(second) == main(1..22) ++ for(number <- 1..13, do: {"22", number})

    # What the main line has received isn't received by a fork.
    assert second.session.ids == %{{:input_received, {:shifu_fork, {"main", 22}}} => {"22", 6}}
  end

  test "a Session goes on after the lines on its Tape", context do
    write(context.tape, LinesTape.entries(table()))

    session = start(context, plugins: [Waits])
    :ok = say_inside(session, "m2", "and?")
    # A subscriber that starts in the middle.
    :ok = Shifu.subscribe(session, %{"main" => 22, "21" => 14, "22" => 13})

    assert_receive {:shifu, _, {:entry, %{line: "21", number: 15, type: :run_finished}}}
    assert_receive {:shifu, _, {:entry, %{line: "main", number: 23}}}
    # The list of plugins comes first, then the Run goes on.
    assert_receive {:shifu, _, {:entry, %{line: "main", number: 24, type: :plugins_changed}}}
    assert_receive {:shifu, _, {:entry, %{line: "main", number: 25, type: :run_restarted}}}
    assert_receive {:shifu, _, {:entry, %{line: "main", number: 26, type: :input_received}}}
    assert %{position: {"main", 26}, run: %{id: {"main", 17}}} = Shifu.status(session)

    # The fork that isn't finished goes on, too.
    assert_receive {:shifu, _, {:entry, %{line: "22", number: 14, type: :run_restarted}}}
    assert %{forks: %{"22" => %{run: %{id: {"22", 5}}}}} = Shifu.status(session)
  end

  test "whoever wants only what comes from now on waits until the lines are known", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    test = self()

    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, {:reading, self()})
      receive(do: (:go -> :ok))
    end)

    # The next thread knows of no line until it has read the Tape.
    old = thread(context)
    Process.exit(old, :kill)
    assert_receive {:reading, reader}
    thread = await(fn -> thread(context) not in [nil, old] && thread(context) end)
    from_now = Task.async(fn -> GenServer.call(thread, {:subscribe, test, %{}, :now}) end)
    # From an entry on it needs none.
    assert Shifu.subscribe(session, %{"main" => 2}) == :ok
    assert Task.yield(from_now, 0) == nil
    send(reader, :go)
    assert Task.await(from_now) == :ok

    :ok = send_and_wait(session, "m2", "hi")
    assert_receive {:shifu, _id, {:entry, %{number: 6, data: %{input_id: "m2"}}}}
    refute_received {:shifu, _id, {:entry, %{number: 2}}}
  end

  describe "a snapshot" do
    # A Run and an input at 1 and 2, then the main line goes on from 1.
    defp rewound do
      LinesTape.new()
      |> LinesTape.add("main", Entry.run_started(:model, true))
      |> LinesTape.add("main", Entry.input_received("m1", "one"))
      |> LinesTape.go_on("main", {"main", 1})
    end

    defp with_snapshots(context, at) do
      tape = Tape.new(context.id, {Memory, server: start_supervised!(Memory, id: :snapshots)})
      entries = LinesTape.entries(rewound())

      for number <- at, reduce: 0 do
        written ->
          group = Enum.slice(entries, written, number - written)
          :ok = Tape.append(tape, "main", written, group)
          {_from, %{session: %{number: ^number}} = state} = load(tape, initial(context.id))
          :ok = Storage.save_snapshot(tape, state)
          number
      end

      last = List.last(at)
      :ok = Tape.append(tape, "main", last, Enum.drop(entries, last))
      {tape, length(entries)}
    end

    test "that isn't on the path gives way to an earlier one", context do
      {tape, length} = with_snapshots(context, [1, 2])
      assert {1, state} = load(tape, initial(context.id))
      assert state.session.number == length
      assert seen(state) == [{"main", 1}, {"main", 3}, {"main", 4}]
    end

    test "is left out without an earlier one", context do
      {tape, _length} = with_snapshots(context, [2])
      assert {0, state} = load(tape, initial(context.id))
      assert seen(state) == [{"main", 1}, {"main", 3}, {"main", 4}]
    end

    test "that can't be asked for leaves the Tape to be read from the start", context do
      {tape, _length} = with_snapshots(context, [1, 2])
      %{adapter: Memory, opts: opts} = tape
      faults = context.faults
      tape = %{tape | adapter: FaultyTape, opts: [faults: faults] ++ opts}
      FaultyTape.break(faults, :load_snapshot, :error)

      assert {0, _state} = load(tape, initial(context.id))
    end

    test "is asked for where a rewind goes back to", context do
      {tape, _length} = with_snapshots(context, [1, 2])
      assert {2, state} = load(tape, initial(context.id), {"main", 2})
      assert seen(state) == [{"main", 1}, {"main", 2}]
      assert {1, state} = load(tape, initial(context.id), {"main", 1})
      assert seen(state) == [{"main", 1}]
      # The numbers that come after it are taken all the same.
      assert state.session.number == 4
    end
  end

  test "a rewind far back, and opening after it, don't try every later snapshot", context do
    server = start_supervised!(Memory, id: :far)
    kept = start_supervised!(%{id: :kept, start: {Agent, :start_link, [fn -> [] end]}})
    reads = :counters.new(1, [])
    storage = {Keeping, server: server, kept: kept, reads: reads}
    opts = [id: context.id, tape: storage, plugins: [Notes], snapshot_every: 4]

    {:ok, session} = Shifu.start_session(opts)
    for n <- 1..100, do: :ok = send_and_wait(session, n, "hi")
    await(fn -> match?(%{run: nil}, Shifu.status(session)) end)
    assert Agent.get(kept, &length/1) > 40

    :counters.put(reads, 1, 0)
    :ok = Shifu.rewind(session, "back", {"main", 3})
    assert :counters.get(reads, 1) < 10

    :ok = Shifu.close_session(context.id)
    :counters.put(reads, 1, 0)
    {:ok, session} = Shifu.start_session(opts)
    await(fn -> match?(%{state: :ready, behind: 0}, Shifu.status(session)) end)
    assert :counters.get(reads, 1) < 10
  end

  test "a list of plugins is that of the path", context do
    list = &%{plugins: [{&1, []}], tools: %{}, forks: %{}, given: nil}

    tape =
      LinesTape.new()
      |> LinesTape.add("main", Entry.plugins_changed(list.(One)))
      |> LinesTape.add("main", note())
      |> LinesTape.add("main", Entry.plugins_changed(list.(Two)))
      |> LinesTape.add("main", fork_call())
      |> LinesTape.go_on("4", {"main", 3})
      |> LinesTape.go_on("main", {"main", 2})

    write(context.tape, LinesTape.entries(tape))
    assert Storage.plugin_list(context.tape, "main") == {:ok, list.(One), false}
    assert Storage.plugin_list(context.tape, "4") == {:ok, list.(Two), false}
    # One that isn't opened.
    assert Storage.plugin_list(context.tape, "7") == {:ok, nil, false}

    empty = %{context.tape | session_id: "empty"}
    assert Storage.plugin_list(empty, "main") == {:ok, nil, true}
  end

  describe "with many random Tapes," do
    # Every test has its own, and says which one it was.
    defp random_tapes(count, check) do
      seed = ExUnit.configuration()[:seed]
      :rand.seed(:exsss, seed)

      for number <- 1..count,
          do: check.(LinesTape.random(5 + :rand.uniform(30)), "seed #{seed}, Tape #{number}")
    end

    # What the forks are at, in the plainest way there is: without an order between the lines.
    defp naive(model) do
      closed = LinesTape.closed(model)

      for fork <- Map.keys(model.last) -- ["main"], into: %{} do
        own = for %{line: ^fork} = entry <- LinesTape.entries(model), do: entry

        last =
          own
          |> Enum.filter(fn
            %{type: :fork_reported, data: data} -> data.fork == fork
            %{type: type} -> type in [:fork_started, :run_started]
          end)
          |> List.last()

        how = if last.type == :fork_reported, do: :idle, else: :running
        how = if fork in closed, do: :closed, else: how
        {fork, %{how: how, asked: LinesTape.asked(model, fork), left: left(model, fork, own)}}
      end
    end

    # What is in no outcome, and in no copy.
    defp left(model, fork, own) do
      {above, _number} = LinesTape.opening(fork)
      closed_above? = above in LinesTape.closed(model)
      on_it = for %{line: ^above} = entry <- model.entries, do: entry
      ended = for %{type: :call_finished, data: data} <- on_it, do: data.call_id
      copied = for %{type: :fork_reported, data: %{at: at}} <- on_it, do: at

      for %{type: type, data: %{calls: calls} = data} = entry <- own,
          not closed_above?,
          type == :fork_closed or data.fork == fork,
          calls -- ended != [] or
            (calls == [] and told?(data) and Entry.position(entry) not in copied),
          do: {entry.number, calls -- ended}
    end

    defp told?(%{reason: :closed}), do: false
    defp told?(_reported_or_failed), do: true

    # A late report may be for calls that have ended, and a line that is closed takes none.
    defp seen(model, lines) do
      for fork <- Map.keys(model.last) -- ["main"], into: %{} do
        {above, _number} = LinesTape.opening(fork)

        ended =
          for %{type: :call_finished, line: ^above, data: data} <- model.entries, do: data.call_id

        left =
          for %{fork: ^fork, number: number, calls: calls} <- Lines.reports(lines, above),
              Lines.how(lines, above) != :closed,
              calls == [] or calls -- ended != [],
              do: {number, calls -- ended}

        {fork, %{how: Lines.how(lines, fork), asked: Lines.asked(lines, fork), left: left}}
      end
    end

    test "the lines are to each other what one gets by going through them" do
      random_tapes(1_000, fn model, message ->
        entries = LinesTape.entries(model)
        assert Lines.merge(%Lines{}, LinesTape.lines(model)) == {:ok, entries}, message
        lines = all(entries)

        assert lines.last == model.last, message
        assert seen(model, lines) == naive(model), message

        for line <- Map.keys(model.last), do: check_positions(model, lines, line, message)
        for _pair <- 1..10, do: check_common(model, lines, message)
      end)
    end

    defp check_positions(model, lines, line, message) do
      ever = for n <- 1..model.last[line], at <- LinesTape.path(model, {line, n}), do: at
      now = LinesTape.path(model, LinesTape.tip(model, line))
      path = Lines.path(lines, Lines.tip(lines, line))
      message = "#{message}, line #{inspect(line)}"

      assert for({of, first, last} <- path, n <- first..last, do: {of, n}) == now, message

      for at <- positions(model.entries) do
        assert Lines.been_at?(lines, line, at) == at in ever, "#{message}, at #{inspect(at)}"
        assert Lines.in_path?(path, at) == at in now, "#{message}, at #{inspect(at)}"
      end
    end

    defp check_common(model, lines, message) do
      all = [@start | positions(model.entries)]
      [one, other] = for _side <- 1..2, do: Enum.random(all)
      line = Enum.random(Map.keys(model.last))
      path = LinesTape.path(model, other)

      shared =
        for {^line, number} = at <- LinesTape.path(model, one), at in path, do: number

      assert Lines.common(Lines.path(lines, one), Lines.path(lines, other), line) ==
               Enum.max(shared, fn -> 0 end),
             "#{message}, what #{inspect(one)} and #{inspect(other)} have in common"
    end

    test "a clock that is wrong changes nothing but the order of two lines" do
      random_tapes(500, fn model, message ->
        off = Map.new(model.last, fn {line, _number} -> {line, :rand.uniform(100) - 50} end)

        wrong =
          for entry <- LinesTape.entries(model),
              do: %{
                entry
                | written_at: DateTime.add(entry.written_at, off[entry.line], :microsecond)
              }

        {:ok, merged} = Lines.merge(%Lines{}, by_line(wrong))
        assert by_line(merged) == by_line(wrong), message
        in_order(positions(merged), model, message)
        {one, other} = {all(merged), all(LinesTape.entries(model))}
        assert %{one | reports: []} == %{other | reports: []}, message
        assert seen(model, one) == seen(model, other), message

        # Also in two parts.
        {earlier, later} = Enum.split(merged, :rand.uniform(length(merged)))
        assert Lines.merge(all(earlier), by_line(later)) == {:ok, later}, message
      end)
    end

    # Everything comes after what it goes on from.
    defp in_order(positions, model, message) do
      Enum.reduce(positions, MapSet.new([@start]), fn position, before ->
        [^position | path] = Enum.reverse(LinesTape.path(model, position))
        assert Enum.at(path, 0, @start) in before, "#{message}, #{inspect(position)}"
        MapSet.put(before, position)
      end)
    end

    test "replay from the start and from every snapshot comes to the same", context do
      server = start_supervised!(Memory, id: :random)
      number = :counters.new(1, [])

      random_tapes(1_000, fn model, message ->
        :counters.add(number, 1, 1)
        check_replay(model, server, "#{context.id} #{:counters.get(number, 1)}", message)
      end)
    end
  end

  defp check_replay(model, server, id, message) do
    entries = LinesTape.entries(model)
    whole = memory(server, id, entries)

    replayed =
      Map.new(model.last, fn {line, _number} ->
        {0, state} = load(whole, initial(id, line))
        tip = LinesTape.tip(model, line)
        assert seen(state) == LinesTape.path(model, tip), "#{message}, line #{inspect(line)}"
        {line, state}
      end)

    for at <- Enum.take_random(1..length(entries), 4),
        do: check_snapshot(model, server, id, at, replayed, message)
  end

  # The main line as it was after so many entries of all lines, with a snapshot of that,
  # for every line.
  defp check_snapshot(model, server, id, at, replayed, message) do
    entries = LinesTape.entries(model)
    known = Enum.take(entries, at)
    short = memory(server, "#{id} to #{at}", known)
    {_from, state} = load(short, initial("#{id} to #{at}"))
    number = state.session.number
    taken = LinesTape.path(model, {"main", number})
    snapshot_id = "#{id} with #{at}"
    one = memory(server, snapshot_id, entries)
    :ok = Storage.save_snapshot(one, put_in(state.session.id, snapshot_id))
    known = MapSet.new(known, &Entry.position/1)

    for {line, _last} <- model.last do
      path = LinesTape.path(model, LinesTape.tip(model, line))
      # A fork's own part isn't in it, whether that is still on the path or not.
      own? = line != "main" and {line, 1} in known
      usable? = not own? and Enum.filter(path, &(&1 in known)) == taken
      {from, again} = load(one, initial(snapshot_id, line))
      context = "#{message}, line #{inspect(line)}, snapshot after #{at}"

      assert from == if(usable?, do: number, else: 0), context
      assert kept(put_in(again.session.id, id)) == kept(replayed[line]), context
    end
  end

  # How the last Run of the main line has ended isn't in a snapshot: that is for forks.
  defp kept(%{session: %{line: "main"}} = state), do: %{state | last_run: nil}
  defp kept(state), do: state

  test "a plugin can't propose what lines are made of", context do
    for {entry, number} <-
          Enum.with_index([
            Entry.fork_started(@start),
            Entry.thread_rewound(@start, nil),
            Entry.fork_reported("2", :ok, nil),
            Entry.run_started(:call, true),
            Entry.run_finished({"main", 2}, :completed),
            fork_call()
          ]) do
      context = %{context | id: "#{context.id} #{number}"}
      session = start(context, plugins: [{Forger, entry: entry}])
      :ok = Shifu.subscribe(session)
      :ok = send_and_wait(session, "m1", "hi")

      assert_receive {:shifu, _, {:notice, {:invalid_proposal, Forger, :only_the_kernel, _}}}
      _state = rest(context)
      assert types(context) == [:run_started, :input_received, :run_finished]
    end
  end
end
