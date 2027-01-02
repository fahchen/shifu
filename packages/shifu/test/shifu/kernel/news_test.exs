defmodule Shifu.Kernel.NewsTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Kernel.News
  alias Shifu.Tape

  setup context do
    server = start_supervised!(Tape.Memory)
    %{tape: Tape.new("#{context.test}", {Tape.Memory, server: server})}
  end

  defp entry(line, number),
    do: Entry.put_position(Entry.custom_recorded("n", number), {line, number}, DateTime.utc_now())

  defp from, do: {self(), make_ref()}

  defp have_read(%{reading: ref} = news) do
    assert_receive {^ref, answer}
    News.have_read(news, answer)
  end

  defp told(news, entries), do: News.heard(news, News.last(entries), entries)

  test "each entry is new once, and what comes before the start waits for that", %{tape: tape} do
    [one, two, three] = for n <- 1..3, do: entry("main", n)
    assert {[], news} = told(News.new(tape), [two, three])
    assert {[^three], news} = News.start(news, %{"main" => 2})
    assert {[], news} = told(news, [one, two, three])
    assert {[], %{reading: nil, last: %{"main" => 3}}} = News.heard(news, %{"main" => 2}, [])
  end

  test "what is missing is read, and what comes meanwhile waits", %{tape: tape} do
    [one, two, three] = for n <- 1..3, do: entry("main", n)
    :ok = Tape.append(tape, "main", 0, [one, two])
    {[], news} = News.start(News.new(tape), %{})
    # Somebody knows more, and says only that.
    assert {[], news} = News.heard(news, %{"main" => 2}, [])
    assert {[], news} = told(news, [three])
    assert {[^one, ^two, ^three], %{reading: nil}} = have_read(news)
  end

  test "what waits is heard of already", %{tape: tape} do
    {[], news} = News.start(News.new(tape), %{"main" => 1})
    refute News.heard_of?(news, "3")
    {[], waits} = News.heard(news, %{"3" => 2}, [entry("3", 2)])
    assert News.waiting(waits) == [{"3", 2}]
    assert News.heard_of?(waits, "3")
    {[_one], taken} = told(news, [entry("3", 1)])
    assert News.waiting(taken) == []
    assert News.heard_of?(taken, "3")
  end

  test "only who has to know where the lines are waits for that", %{tape: tape} do
    [{pid, start}, {pid, now}] = [from(), from()]
    {[], news} = News.subscribe(News.new(tape), self(), %{}, :start, {self(), start})
    assert_receive {^start, :ok}
    {[], news} = News.subscribe(news, self(), %{}, :now, {self(), now})
    refute_received {^now, _answer}
    assert {:goes_on, news} = News.storage_failed(news)
    assert_receive {^now, {:error, :storage_down}}
    assert {[], %{jobs: {[], []}}} = News.start(news, %{})
  end

  test "a read that fails is tried again, and who waits is answered", %{tape: tape} do
    {[], news} = News.start(News.new(tape), %{"main" => 1})
    {_pid, tag} = from = from()
    {[], news} = News.subscribe(news, self(), %{}, :start, from)
    refute_received {^tag, _answer}
    Process.demonitor(news.reading, [:flush])
    assert {[], %{reading: :pause} = news} = News.have_read(news, {:error, :down})
    assert_receive {^tag, :ok}
    assert_receive :read_news
    assert {[], %{reading: ref}} = News.read_again(news)
    assert is_reference(ref)
  end

  test "the storage is given up after a minute without a group or a pause", %{tape: tape} do
    now = System.monotonic_time(:millisecond)
    {[], news} = News.start(News.new(tape), %{})
    after_a_minute = %{news | down: {now - 60_000, now}}
    assert {:over, _news} = News.storage_failed(after_a_minute)

    assert {[_one], news} = told(after_a_minute, [entry("main", 1)])
    assert {:goes_on, _news} = News.storage_failed(news)

    # As long as one request may take doesn't count as a pause.
    paused = &%{after_a_minute | tape: put_in(tape.opts[:timeout], &1), down: &2}
    pause = {now - 80_000, now - 18_000}
    assert {:goes_on, _news} = News.storage_failed(paused.(1_000, pause))
    assert {:over, _news} = News.storage_failed(paused.(10_000, pause))
    assert {:goes_on, _news} = News.storage_failed(paused.(:infinity, pause))
  end
end
