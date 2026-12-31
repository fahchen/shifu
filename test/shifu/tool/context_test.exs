defmodule Shifu.Tool.ContextTest do
  use ExUnit.Case, async: true

  alias Shifu.Tool.Context

  doctest Context

  test "the idempotency key names the Session and the call" do
    context = %Context{
      session_id: "s_1",
      call_id: 4,
      thread: :thread,
      session: nil,
      emit: fn _chunk -> :ok end
    }

    assert Context.idempotency_key(context) == "s_1:4"
    assert Context.idempotency_key(%{context | line: "21/25"}) == "s_1:4@21/25"
    assert context.session == nil
  end
end
