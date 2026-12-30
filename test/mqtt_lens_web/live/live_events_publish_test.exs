defmodule MqttLensWeb.LiveEventsPublishTest do
  @moduledoc """
  The three send events in the allow-list of `MqttLensWeb.LiveEvents` (ml-orl.8, criterion 2).

  Spec: features/publish.md, P4.2, P4.3, P4.6 and P6.9. The general contract is in
  `MqttLensWeb.LiveEventsTest`.

    | event             | event_key          | keys                 | dropped keys                         |
    |-------------------|--------------------|----------------------|--------------------------------------|
    | `prepare_publish` | `:prepare_publish` | `topic`, `payload`   | `_unused_topic`, `_unused_payload`   |
    | `confirm_publish` | `:confirm_publish` | `draft`              | `value`                              |
    | `cancel_publish`  | `:cancel_publish`  | none                 | `value`                              |

  Only `payload` of `prepare_publish` can have 16 384 bytes. Each other parameter has at most
  1 024 bytes.

  Not async: the log tests change the global logger level.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias MqttLensWeb.LiveEvents

  @moduletag :capture_log

  @max 1_024
  @max_payload 16_384
  @sub "sub-0123-test-user"

  @prepare %{"topic" => "lab/test/a/set", "payload" => "on"}
  @confirm %{"draft" => "0123456789abcdef0123456789abcdef"}

  @events [
    {"prepare_publish", @prepare, :prepare_publish, ["_unused_topic", "_unused_payload"]},
    {"confirm_publish", @confirm, :confirm_publish, ["value"]},
    {"cancel_publish", %{}, :cancel_publish, ["value"]}
  ]

  # Keys of LiveView for other bindings, keys of an attacker, and the values that no user sets.
  @extra ~w(qos retain topic payload draft value _target _unused_topic _unused_payload) ++
           ~w(_unused_draft _unused_value _unused_ _unused_qos send_id deadline sub evil) ++
           ["", "Topic", "payload ", "topic[]"]

  test "a valid event gives its key and its values" do
    for {event, params, key, _dropped} <- @events do
      assert LiveEvents.check(event, params) == {:ok, key, params}
      assert LiveEvents.check(event, params, @sub) == {:ok, key, params}
    end
  end

  describe "the payload (P4.2, P4.3)" do
    test "is not changed" do
      for payload <- ["", " ", "\n", "a\r\nb\t c \n", "\u202Ea\u200B", <<0>>, "{\"a\": 1 }", "é"] do
        params = %{@prepare | "payload" => payload}
        assert LiveEvents.check("prepare_publish", params) == {:ok, :prepare_publish, params}
      end
    end

    test "has at most 16 384 bytes, not characters" do
      for payload <- [
            String.duplicate("a", @max_payload),
            String.duplicate("\n", @max_payload),
            String.duplicate("é", div(@max_payload, 2))
          ] do
        assert byte_size(payload) == @max_payload
        params = %{@prepare | "payload" => payload}
        assert {:ok, _, %{"payload" => ^payload}} = LiveEvents.check("prepare_publish", params)

        longer = %{@prepare | "payload" => payload <> "a"}
        assert LiveEvents.check("prepare_publish", longer) == {:error, :too_long}
      end
    end

    test "that is not UTF-8 text is rejected" do
      for payload <- [<<0xFF>>, "a" <> <<0xC3>>, <<0xED, 0xA0, 0x80>>] do
        params = %{@prepare | "payload" => payload}
        assert LiveEvents.check("prepare_publish", params) == {:error, :bad_encoding}
      end
    end
  end

  test "each other parameter keeps the limit of 1 024 bytes (P4.3)" do
    ok = String.duplicate("a", @max)
    long = ok <> "a"

    for {event, params, key} <- [
          {"prepare_publish", @prepare, "topic"},
          {"confirm_publish", @confirm, "draft"},
          {"select_topic", %{"topic" => ""}, "topic"},
          {"expand_node", %{"node" => ""}, "node"},
          {"set_filter", %{"filter" => ""}, "filter"}
        ] do
      assert {:ok, _, %{^key => ^ok}} = LiveEvents.check(event, %{params | key => ok})
      assert LiveEvents.check(event, %{params | key => long}) == {:error, :too_long}, event
    end
  end

  describe "extra keys (P4.6)" do
    test "the keys of the table are dropped, and their values are not read" do
      for {event, params, key, dropped} <- @events,
          value <- ["", "x", <<0xFF>>, 1, nil, %{"a" => 1}, String.duplicate("a", 20_000)] do
        all = Map.merge(params, Map.new(dropped, &{&1, value}))
        assert LiveEvents.check(event, all) == {:ok, key, params}, "#{event} #{inspect(dropped)}"
      end
    end

    test "SECURITY: each other key rejects the event" do
      for {event, params, _key, dropped} <- @events,
          extra <- (@extra -- dropped) -- Map.keys(params) do
        assert LiveEvents.check(event, Map.put(params, extra, "0")) == {:error, :unexpected_key},
               "#{event} with #{inspect(extra)}"
      end
    end

    test "no other event permits the new keys" do
      for {event, params} <- [
            {"select_topic", %{"topic" => "a"}},
            {"set_filter", %{"filter" => "a"}},
            {"pause", %{}}
          ],
          extra <- ["payload", "draft", "_unused_topic", "_unused_payload"] do
        assert LiveEvents.check(event, Map.put(params, extra, "a")) == {:error, :unexpected_key}
      end
    end
  end

  test "a missing key and a value that is no text are rejected" do
    for {event, params, _key, _dropped} <- @events, key <- Map.keys(params) do
      assert LiveEvents.check(event, Map.delete(params, key)) == {:error, :missing_key}

      for value <- [nil, 1, true, [], ["a"], %{}, %{"a" => "b"}] do
        assert LiveEvents.check(event, %{params | key => value}) == {:error, :bad_type}
      end
    end

    for {event, _params, _key, _dropped} <- @events, params <- [nil, [], "a", 1] do
      assert LiveEvents.check(event, params) == {:error, :bad_params}
    end
  end

  test "an event name that is almost correct is unknown" do
    for event <- ["publish", "send_publish", "Prepare_publish", "confirm_publish ", "prepare"] do
      assert LiveEvents.check(event, @prepare) == {:error, :unknown_event}
    end
  end

  test "P6.9: a rejected event logs authz_denied with no value and no key of it" do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    for {event, params, _key, _dropped} <- @events do
      hostile = Map.new(params, fn {key, _} -> {key, "HOSTILE-VALUE-1"} end)

      log =
        capture_log(fn ->
          LiveEvents.check(event, Map.put(hostile, "HOSTILE-KEY-2", "HOSTILE-VALUE-3"), @sub)
        end)

      assert log =~ "authz_denied sub=#{inspect(@sub)} event=#{event} reason=unexpected_key"
      refute log =~ "HOSTILE"
    end
  end

  test "SECURITY: the input makes no atom, also not the ID of a draft" do
    random = fn -> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower) end

    run = fn ->
      for _ <- 1..200 do
        LiveEvents.check("confirm_publish", %{"draft" => random.()})
        LiveEvents.check("prepare_publish", %{"topic" => random.(), "payload" => random.()})
        LiveEvents.check("cancel_publish", %{random.() => random.()})
      end
    end

    run.()
    before = :erlang.system_info(:atom_count)
    run.()
    assert :erlang.system_info(:atom_count) == before
  end
end
