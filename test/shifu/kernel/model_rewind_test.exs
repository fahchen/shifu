defmodule Shifu.Kernel.ModelRewindTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Kernel.ModelRewind

  test "nothing goes back once the plugins have started over with another list", context do
    _session = start(context)
    %{runtime: runtime} = rest(context)
    change = %{from: nil, setup: %{base: :another}, refused: nil}
    runtime = %{runtime | change: change, rewinding: %{}}
    after_it = ModelRewind.go_back(runtime, nil, {:group, []}, nil)
    assert after_it.rewinding == nil
    assert after_it.kernel == runtime.kernel
  end
end
