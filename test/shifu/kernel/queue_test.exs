defmodule Shifu.Kernel.QueueTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Kernel.Queue

  @one Entry.input_received("m1", "one")
  @two Entry.input_received("m2", "two")

  test "what the Run is about to write is done once" do
    queue = %Queue{} |> Queue.add(@one, :a) |> Queue.add(@one, :b) |> Queue.take()
    assert Queue.next(queue) == @one
    assert {froms, queue} = Queue.done(queue, @one)
    assert Enum.sort(froms) == [:a, :b]
    assert Queue.done(queue, @one) == {[], queue}
  end

  test "what the Run hasn't written goes first in the next one" do
    queue = %Queue{} |> Queue.add(@one, :a) |> Queue.take() |> Queue.add(@two, :b)
    assert Queue.count(queue) == 2
    again = queue |> Queue.give_back() |> Queue.take()
    assert Queue.next(again) == @one
    assert {[:a], rest} = Queue.done(again, @one)
    assert Queue.next(rest) == @two
  end
end
