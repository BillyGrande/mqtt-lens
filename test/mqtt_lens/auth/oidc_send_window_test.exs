defmodule MqttLens.Auth.OidcSendWindowTest do
  @moduledoc """
  `MqttLens.Auth.Oidc.send_window_ms/3` (ml-orl.6).

  Spec: features/publish.md, rules P2.2, P7.1 and P7.8.

  Contract under test:

    * `send_window_ms(claims, publish, now_ms)` gives the length of the send window of a
      session that starts now, in milliseconds. `0` is a closed window. It is pure and it does
      not raise.
    * `claims` are the checked claims of the ID token. `publish` is the value of the app env
      key `:publish` (the map of `MqttLens.Config.Publish`, or `nil`). `now_ms` is the Unix
      time in milliseconds. `send_window_ms/2` uses `System.system_time(:millisecond)`.
    * Sending off: `0`. Only a map with `enabled: true` is on.
    * `require_fresh_login: false`: the full window, and `auth_time` has no effect.
    * Each other value of `require_fresh_login`: the earlier of the two ends of P7.8. A bad
      `auth_time` gives `0`.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Auth.Oidc

  # A Unix time with a part of a second.
  @now_s 1_800_000_000
  @now_ms @now_s * 1_000 + 250
  @window_ms 15 * 60_000

  @on %{
    enabled: true,
    anonymous: false,
    username: "sender",
    password: nil,
    client_id: "mqtt-lens-pub",
    allowed_topics: ["lab/test/+/set"],
    send_window_minutes: 15,
    require_fresh_login: true,
    max_payload_bytes: 4096,
    user_events_per_minute: 20,
    total_sends_per_minute: 30
  }

  defp window(auth_time, publish \\ @on),
    do: Oidc.send_window_ms(%{"sub" => "user-1", "auth_time" => auth_time}, publish, @now_ms)

  describe "sending is off (P2.2)" do
    test "gives a closed window" do
      off = [
        nil,
        %{@on | enabled: false},
        %{@on | enabled: "true"},
        %{@on | enabled: 1},
        %{@on | enabled: nil},
        Map.delete(@on, :enabled),
        %{},
        [enabled: true, send_window_minutes: 15, require_fresh_login: false],
        true
      ]

      for publish <- off, fresh <- [true, false] do
        publish =
          if is_map(publish), do: Map.put(publish, :require_fresh_login, fresh), else: publish

        assert window(@now_s, publish) == 0, inspect(publish)
      end
    end
  end

  describe "require_fresh_login = false (P7.1)" do
    test "gives the full window" do
      for minutes <- [1, 7, 15, 60] do
        publish = %{@on | require_fresh_login: false, send_window_minutes: minutes}
        assert Oidc.send_window_ms(%{"sub" => "user-1"}, publish, @now_ms) == minutes * 60_000
      end
    end

    test "auth_time has no effect" do
      publish = %{@on | require_fresh_login: false}

      for auth_time <- [0, @now_s - 86_400, @now_s, @now_s + 86_400, nil, "x"] do
        assert window(auth_time, publish) == @window_ms
      end
    end
  end

  describe "a send_window_minutes that the config does not permit" do
    test "gives a closed window" do
      for minutes <- [0, -1, 61, 15.0, "15", nil, :infinity], fresh <- [true, false] do
        publish = %{@on | require_fresh_login: fresh, send_window_minutes: minutes}
        assert window(@now_s, publish) == 0, inspect({minutes, fresh})
      end

      for fresh <- [true, false] do
        publish = @on |> Map.delete(:send_window_minutes) |> Map.put(:require_fresh_login, fresh)
        assert window(@now_s, publish) == 0
      end
    end
  end

  describe "require_fresh_login = true (P7.8)" do
    test "the window ends at auth_time plus the window" do
      assert window(@now_s) == @window_ms - 250
      assert window(@now_s - 1) == @window_ms - 1_250
      assert window(@now_s - 300) == @window_ms - 300_250
      assert window(@now_s - 899) == 750
    end

    test "is closed at and after auth_time plus the window" do
      for age <- [900, 901, 3_600, 86_400, @now_s, @now_s + 5] do
        assert window(@now_s - age) == 0, "age #{age} s"
      end
    end

    test "auth_time in the future never makes the window longer" do
      for ahead <- [1, 30, 60], do: assert(window(@now_s + ahead) == @window_ms)
    end

    test "auth_time more than 60 s in the future is closed" do
      # 60 s and 1 ms after now is the first value that is too late.
      exact = @now_s * 1_000
      claims = &%{"auth_time" => @now_s + &1}

      assert Oidc.send_window_ms(claims.(60), @on, exact) == @window_ms
      assert Oidc.send_window_ms(claims.(60), @on, exact - 1) == 0
      assert Oidc.send_window_ms(claims.(61), @on, exact) == 0
      assert Oidc.send_window_ms(claims.(86_400), @on, exact) == 0
      # Milliseconds in place of seconds.
      assert window(@now_ms) == 0
    end

    test "a missing auth_time is closed, and iat does not replace it" do
      claims = %{"sub" => "user-1", "iat" => @now_s, "exp" => @now_s + 300}
      assert Oidc.send_window_ms(claims, @on, @now_ms) == 0
      assert Oidc.send_window_ms(%{}, @on, @now_ms) == 0
    end

    test "an auth_time that is not an integer is closed" do
      bad = [nil, true, "", Integer.to_string(@now_s), @now_s / 1, [@now_s], %{"t" => @now_s}]
      for value <- bad, do: assert(window(value) == 0, inspect(value))
    end

    test "only the exact value false turns the check off" do
      for value <- [nil, "false", 0, :no] do
        publish = %{@on | require_fresh_login: value}
        assert window(@now_s - 300, publish) == @window_ms - 300_250
        assert Oidc.send_window_ms(%{}, publish, @now_ms) == 0
      end

      assert Oidc.send_window_ms(%{}, Map.delete(@on, :require_fresh_login), @now_ms) == 0
    end
  end

  test "send_window_ms/2 uses the system time" do
    before = System.system_time(:millisecond)
    auth_time = div(before, 1_000) - 300
    left = Oidc.send_window_ms(%{"auth_time" => auth_time}, @on)
    later = System.system_time(:millisecond)

    ends_at = auth_time * 1_000 + @window_ms
    assert left in (ends_at - later)..(ends_at - before)
  end
end
