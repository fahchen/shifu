defmodule Shifu.Plugins.Model.RequestTest do
  use ExUnit.Case, async: true

  alias Shifu.Plugins.Model.Request

  @secret "sk-very secret"

  test "hides a secret in the forms a service may repeat" do
    for form <- [
          @secret,
          URI.encode(@secret),
          URI.encode_www_form(@secret),
          @secret |> JSON.encode!() |> String.slice(1..-2//1)
        ] do
      assert Request.hide("bad #{form}", [@secret]) == "bad [secret]"
    end
  end

  test "hides a secret that isn't text, as it is printed" do
    secret = <<"sk-very-", 255, "secret">>
    printed = inspect(secret, limit: :infinity, printable_limit: :infinity)

    assert Request.hide("bad #{printed}", [secret]) == "bad [secret]"
  end

  test "leaves a short secret as it is" do
    assert Request.hide("bad short", ["short"]) == "bad short"
  end
end
