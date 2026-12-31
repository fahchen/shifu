defmodule Shifu.Tool.ContextTest do
  use ExUnit.Case, async: true

  alias Shifu.Tool.Context

  doctest Context

  test "the idempotency key names the Session, the line and the call" do
    context = %Context{
      session_id: "s_1",
      line: "main",
      call_id: {"main", 4},
      thread: :thread,
      session: nil,
      emit: fn _chunk -> :ok end
    }

    assert Context.idempotency_key(context) == "s_1:main:4"
    fork = %{context | line: "21/25", call_id: {"21/25", 4}}
    assert Context.idempotency_key(fork) == "s_1:21/25:4"
    assert context.session == nil
  end
end
