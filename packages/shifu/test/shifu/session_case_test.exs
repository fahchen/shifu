defmodule Shifu.SessionCaseTest do
  # What the helpers of the tests answer in moments that hardly ever come up.
  use Shifu.SessionCase, async: true

  alias Shifu.Kernel.Names

  defmodule Ends do
    @moduledoc "Stands in for a line with an open Run, and ends at the first entry."
    use GenServer

    @impl GenServer
    def init(nil), do: {:ok, nil}

    @impl GenServer
    def handle_call(:forks, _from, nil), do: {:reply, [], nil}
    def handle_call(:status, _from, nil), do: {:reply, %{run: %{}}, nil}
    def handle_call({:take, _entry}, _from, nil), do: {:stop, :shutdown, nil}
  end

  test "a line that is gone", context do
    refute calls_settled?(context)
    refute retrying?(context)
    assert worker(context, {"main", 1}) == nil
  end

  test "how a call ended that is open on another line" do
    entry = Shifu.Entry.call_finished({"main", 2}, :cancelled, :forked)
    entry = Shifu.Entry.put_position(entry, {"2", 1}, DateTime.utc_now())
    assert endings([entry]) == [{{"main", 2}, :cancelled, :forked}]
  end

  test "a line that ends before it answers", %{id: id} do
    start = [Ends, nil, [name: Names.via({:thread, id})]]
    spec = %{id: Ends, start: {GenServer, :start_link, start}, restart: :temporary}
    start_supervised!(spec)
    assert say_inside(id, "m1", "hi") == {:error, {:no_reply, :shutdown}}
  end
end
