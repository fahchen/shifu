# Only a test that fails waits for this long.
# `:real_model` asks a real service, see test/shifu/model/real_model_test.exs.
ExUnit.start(assert_receive_timeout: 2_000, exclude: [:real_model])
:ok = Shifu.Held.start()
