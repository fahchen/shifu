# Only a test that fails waits for all of `:assert_receive_timeout`. What the kernel tries
# again comes after 200 ms at the latest.
ExUnit.start(
  assert_receive_timeout: 300,
  capture_log: true,
  colors: [enabled: false]
)

:ok = Shifu.Held.start()
