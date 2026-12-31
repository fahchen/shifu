# Only a test that fails waits for this long. Some tests break a scenario after each of
# its entries, which takes more than ExUnit's minute on a machine with much else to do.
# `:real_model` asks a real service, see test/shifu/model/real_model_test.exs.
ExUnit.start(
  capture_log: true,
  exclude: [:real_model],
  colors: [enabled: false]
)

:ok = Shifu.Held.start()
