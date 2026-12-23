defmodule Shifu.Executor.ContextTest do
  use ExUnit.Case, async: true

  alias Shifu.Executor.Context

  test "the idempotency key names the Session and the call" do
    context = %Context{
      session_id: "s_1",
      call_id: 4,
      agent: :agent,
      emit: fn _chunk -> :ok end
    }

    assert Context.idempotency_key(context) == "s_1:4"
    assert context.session == nil
    assert context.opts == []
  end
end
