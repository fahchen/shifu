# Only a test that fails waits for all of `:assert_receive_timeout`. What the kernel tries
# again comes after 200 ms at the latest.
# `:real_model` asks a real service, see test/shifu/plugins/model/real_model_test.exs.
ExUnit.start(
  assert_receive_timeout: 300,
  capture_log: true,
  exclude: [:real_model],
  colors: [enabled: false]
)

:ok = Shifu.Held.start()
