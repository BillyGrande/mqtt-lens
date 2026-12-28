defmodule MqttLensWeb.LiveEventsTest do
  @moduledoc """
  Tests of `MqttLensWeb.LiveEvents` (ml-dek.2, criteria 1-5).

  Specs: features/authorization.md#liveview-event-rule-t4, architecture/threat-model.md
  (T4, T7), architecture/observability.md (`authz_denied`), features/web-security.md
  ("Request limits", event parameter length).

  Contract under test (the criteria do not name all of these, the tests fix them):

    * `check(event, params) :: {:ok, event_key, values} | {:error, reason}`.
    * `check(event, params, sub)` returns the same result as `check/2`. When it returns
      `{:error, reason}`, it logs the event `authz_denied` with `sub`, a fixed event label
      and `reason`. A valid event is not logged.
    * The allow-list and the event keys:

        | event          | event_key       | keys       |
        |----------------|-----------------|------------|
        | `select_topic` | `:select_topic` | `"topic"`  |
        | `expand_node`  | `:expand_node`  | `"node"`   |
        | `set_filter`   | `:set_filter`   | `"filter"` (`""` = no filter) |
        | `pause`        | `:pause`        | none       |
        | `resume`       | `:resume`       | none       |
        | `collapse_list` | `:collapse_list` | none     |
        | `expand_list`  | `:expand_list`  | none       |
        | `highlight_on` | `:highlight_on` | none       |
        | `highlight_off` | `:highlight_off` | none     |
        | `set_view`     | `:set_view`     | `"view"` (`"text"`, `"json"` or `"hex"`) |

    * `values` has exactly the keys of the event, with the string values of the input.
      Extra keys that LiveView adds (documented in the moduledoc) are dropped. Each other
      extra key rejects the event.
    * `reason` is an atom (not `nil`, `true` or `false`). The tests do not fix the names.
    * The event label in the log is the event name for a known event and `"unknown"` for an
      unknown event. The log of a rejected event has the event name `authz_denied` in the
      metadata key `:event` or in the text. The sub, the label and the reason are in the
      text or in the metadata.
    * A string value is at most 1 024 bytes (bytes, not characters).

  The tests are not async: the log tests change the global logger level.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog

  alias MqttLensWeb.LiveEvents

  @max 1_024

  @valid [
    {"select_topic", %{"topic" => "sensors/kitchen/temp"}, :select_topic},
    {"expand_node", %{"node" => "sensors/kitchen"}, :expand_node},
    {"set_filter", %{"filter" => "sensors/+/temp"}, :set_filter},
    {"set_filter", %{"filter" => ""}, :set_filter},
    {"pause", %{}, :pause},
    {"resume", %{}, :resume},
    {"collapse_list", %{}, :collapse_list},
    {"expand_list", %{}, :expand_list},
    {"highlight_on", %{}, :highlight_on},
    {"highlight_off", %{}, :highlight_off},
    {"set_view", %{"view" => "text"}, :set_view},
    {"set_view", %{"view" => "json"}, :set_view},
    {"set_view", %{"view" => "hex"}, :set_view}
  ]

  # One event for each allowed event name, with its one key (or none).
  @with_key [
    {"select_topic", "topic", "a/b"},
    {"expand_node", "node", "a"},
    {"set_filter", "filter", "a/#"},
    {"set_view", "view", "json"}
  ]

  # The events with no key.
  @no_key ["pause", "resume", "collapse_list", "expand_list", "highlight_on", "highlight_off"]

  @hostile_topic "secret/<script>alert(1)</script>/HOSTILE-TOPIC-7f3a"
  @hostile_event "HOSTILE-EVENT-9c1e<img src=x onerror=alert(1)>"
  @sub "sub-0123-test-user"

  defp assert_reason({:error, reason}) do
    assert is_atom(reason)
    refute reason in [nil, true, false]
    reason
  end

  defp assert_reason(other), do: flunk("expected {:error, reason}, got: #{inspect(other)}")

  # --- criterion 1: valid events ------------------------------------------------

  describe "criterion 1: valid events" do
    for {event, params, key} <- @valid do
      @event event
      @params params
      @key key
      test "#{event} #{inspect(params)} gives {:ok, #{inspect(key)}, values}" do
        assert {:ok, @key, values} = LiveEvents.check(@event, @params)
        assert values == @params
        assert Enum.all?(Map.keys(values), &is_binary/1)
      end
    end

    test "check/3 returns the same result as check/2 for valid events" do
      for {event, params, _key} <- @valid do
        assert LiveEvents.check(event, params, @sub) == LiveEvents.check(event, params)
      end
    end

    test "a value of exactly 1 024 bytes is accepted" do
      value = String.duplicate("a", @max)

      assert {:ok, :select_topic, %{"topic" => ^value}} =
               LiveEvents.check("select_topic", %{"topic" => value})
    end

    test "a value of 1 024 bytes in 2-byte characters is accepted" do
      value = String.duplicate("é", div(@max, 2))
      assert byte_size(value) == @max

      assert {:ok, :set_filter, %{"filter" => ^value}} =
               LiveEvents.check("set_filter", %{"filter" => value})
    end

    test "values never has a key that the event does not expect" do
      # Possible LiveView keys and other keys: either the event is rejected, or the extra
      # key is dropped. It never gets into values.
      extras = ["value", "_target", "_unused_topic", "key", "evil", "topic2"]

      for {event, key, value} <- @with_key, extra <- extras, extra != key do
        case LiveEvents.check(event, %{key => value, extra => "x"}) do
          {:ok, _event_key, values} -> assert Map.keys(values) == [key]
          {:error, reason} -> assert is_atom(reason)
        end
      end
    end

    test "input that is not a binary event name or not a map of params is rejected" do
      for {event, params} <- [
            {:select_topic, %{"topic" => "a"}},
            {nil, %{}},
            {123, %{}},
            {~c"pause", %{}},
            {"pause", nil},
            {"pause", []},
            {"pause", "x"},
            {"collapse_list", nil},
            {"collapse_list", []},
            {"collapse_list", "x"},
            {"expand_list", nil},
            {"expand_list", []},
            {"expand_list", "x"},
            {"highlight_on", nil},
            {"highlight_on", []},
            {"highlight_on", "x"},
            {"highlight_off", nil},
            {"highlight_off", []},
            {"highlight_off", "x"},
            {"select_topic", [{"topic", "a"}]},
            {"select_topic", %{topic: "a"}}
          ] do
        assert_reason(LiveEvents.check(event, params))
      end
    end
  end

  # --- criterion 2: rejected events ---------------------------------------------

  describe "criterion 2: rejected events" do
    test "an unknown event name" do
      for event <- [
            "publish",
            "delete_topic",
            "Select_topic",
            "select_topic ",
            "select_topic\0",
            "toggle_list",
            "Collapse_list",
            "expand_list ",
            "highlight",
            "toggle_highlight",
            "Highlight_on",
            "highlight_off ",
            "",
            "handle_event",
            "erlang",
            @hostile_event
          ] do
        assert_reason(LiveEvents.check(event, %{}))
        assert_reason(LiveEvents.check(event, %{"topic" => "a"}))
      end
    end

    test "a missing key" do
      for {event, _key, _value} <- @with_key do
        assert_reason(LiveEvents.check(event, %{}))
      end
    end

    test "an extra key that LiveView does not add" do
      for {event, key, value} <- @with_key, extra <- ["evil", "topic2", "__struct__", "TOPIC"] do
        assert_reason(LiveEvents.check(event, %{key => value, extra => "x"}))
      end

      for event <- @no_key do
        assert_reason(LiveEvents.check(event, %{"topic" => "a/b"}))
        assert_reason(LiveEvents.check(event, %{"evil" => "x"}))
        assert_reason(LiveEvents.check(event, %{"value" => "", "evil" => "x"}))
      end
    end

    # LiveView adds `value` to a click on a button.
    test "an event with no key drops the key value, and permits no other key" do
      for event <- @no_key do
        assert {:ok, _event_key, values} = LiveEvents.check(event, %{"value" => "x"})
        assert values == %{}
      end
    end

    test "a value that is not a binary" do
      for {event, key, _value} <- @with_key,
          bad <- [nil, 1, 1.5, true, :text, ["a"], %{"a" => "b"}, {"a"}, ~c"abc"] do
        assert_reason(LiveEvents.check(event, %{key => bad}))
      end
    end

    test "a value that is not valid UTF-8" do
      for {event, key, _value} <- @with_key,
          bad <- [<<0xFF>>, <<0xC3>>, "a/b" <> <<0xE2, 0x82>>, <<0xC0, 0xAF>>] do
        assert_reason(LiveEvents.check(event, %{key => bad}))
      end
    end

    test "a value longer than 1 024 bytes" do
      long = String.duplicate("a", @max + 1)
      wide = String.duplicate("é", div(@max, 2) + 1)
      assert String.length(wide) < @max

      for {event, key, _value} <- @with_key, bad <- [long, wide] do
        assert_reason(LiveEvents.check(event, %{key => bad}))
      end
    end

    test "check/3 returns the same result as check/2 for rejected events" do
      capture_log(fn ->
        for {event, params} <- [
              {"publish", %{}},
              {"select_topic", %{}},
              {"select_topic", %{"topic" => 1}},
              {"set_view", %{"view" => "TEXT"}}
            ] do
          assert LiveEvents.check(event, params, @sub) == LiveEvents.check(event, params)
        end
      end)
    end
  end

  # --- criterion 3: set_view values ---------------------------------------------

  describe "criterion 3: set_view" do
    test "accepts only text, json and hex" do
      for view <- ["text", "json", "hex"] do
        assert {:ok, :set_view, %{"view" => ^view}} =
                 LiveEvents.check("set_view", %{"view" => view})
      end
    end

    test "rejects other strings, other case and atoms" do
      for view <- [
            "TEXT",
            "Json",
            "HEX",
            "html",
            "raw",
            "",
            " text",
            "text ",
            "text\0",
            "json,hex",
            :text,
            :json,
            :hex
          ] do
        assert_reason(LiveEvents.check("set_view", %{"view" => view}))
      end
    end
  end

  # --- criterion 4: authz_denied log --------------------------------------------

  describe "criterion 4: authz_denied log" do
    setup [:debug_logs, :attach_log_probe]

    test "a rejected known event logs authz_denied with sub, label and reason" do
      params = %{"topic" => @hostile_topic, "evil" => "HOSTILE-VALUE-55aa"}
      reason = assert_reason(LiveEvents.check("select_topic", params, @sub))

      [event] = denied_events()
      dump = event_dump(event)
      assert dump =~ @sub
      assert dump =~ "select_topic"
      assert dump =~ Atom.to_string(reason)
      refute dump =~ @hostile_topic
      refute dump =~ "HOSTILE-TOPIC"
      refute dump =~ "HOSTILE-VALUE"
      refute dump =~ "evil"
    end

    test "a rejected event with no key logs its label, the sub and the reason" do
      for event <- @no_key do
        params = %{"evil" => "HOSTILE-VALUE-55aa"}
        reason = assert_reason(LiveEvents.check(event, params, @sub))

        [log] = denied_events()
        dump = event_dump(log)
        assert dump =~ @sub
        assert dump =~ "event=#{event}"
        assert dump =~ Atom.to_string(reason)
        refute dump =~ "HOSTILE"
        refute dump =~ "evil"
      end
    end

    test "an unknown event logs the label unknown and not the event name" do
      params = %{"topic" => @hostile_topic}
      reason = assert_reason(LiveEvents.check(@hostile_event, params, @sub))

      [event] = denied_events()
      dump = event_dump(event)
      assert dump =~ @sub
      assert dump =~ "unknown"
      assert dump =~ Atom.to_string(reason)
      refute dump =~ "HOSTILE-EVENT"
      refute dump =~ "<img"
      refute dump =~ "HOSTILE-TOPIC"
    end

    test "a bad value is not logged" do
      for {event, key, _value} <- @with_key,
          bad <- [
            "HOSTILE-LONG-" <> String.duplicate("z", @max),
            "HOSTILE-UTF8-" <> <<0xFF>>
          ] do
        assert_reason(LiveEvents.check(event, %{key => bad}, @sub))
        [log] = denied_events()
        dump = event_dump(log)
        assert dump =~ event
        refute dump =~ "HOSTILE"
      end
    end

    test "the captured log text has no hostile input" do
      log =
        capture_log(fn ->
          LiveEvents.check(@hostile_event, %{"topic" => @hostile_topic}, @sub)
          LiveEvents.check("select_topic", %{"topic" => @hostile_topic, "x" => "y"}, @sub)
          LiveEvents.check("set_view", %{"view" => "HOSTILE-VIEW"}, @sub)
        end)

      assert log =~ "authz_denied"
      refute log =~ "HOSTILE"
      refute log =~ "<script>"
      refute log =~ "<img"
    end

    test "a valid event does not log authz_denied" do
      for {event, params, _key} <- @valid do
        assert {:ok, _, _} = LiveEvents.check(event, params, @sub)
      end

      assert denied_events() == []
    end
  end

  # --- criterion 5: no atoms from input -----------------------------------------

  test "criterion 5: 1 000 random events make no atoms" do
    names =
      ["select_topic", "expand_node", "set_filter", "pause", "resume", "set_view"] ++
        ["collapse_list", "expand_list", "highlight_on", "highlight_off"]

    keys = ["topic", "node", "filter", "view", "value", "_target"]

    random = fn n -> Base.url_encode64(:crypto.strong_rand_bytes(n), padding: false) end

    gen = fn i ->
      event =
        case rem(i, 3) do
          0 -> Enum.at(names, rem(i, 10))
          1 -> "ev_" <> random.(8)
          _ -> :crypto.strong_rand_bytes(6)
        end

      key = if rem(i, 4) == 0, do: "k_" <> random.(6), else: Enum.at(keys, rem(i, 6))

      value =
        case rem(i, 5) do
          0 -> "v_" <> random.(10)
          1 -> :crypto.strong_rand_bytes(8)
          2 -> String.duplicate("x", @max + 1)
          3 -> "text"
          _ -> random.(4)
        end

      params = if rem(i, 7) == 0, do: %{}, else: %{key => value, ("x_" <> random.(5)) => value}

      params =
        if rem(i, 2) == 0, do: Map.delete(params, Enum.at(Map.keys(params), -1)), else: params

      {event, params}
    end

    # Warm up: load the code and the reason atoms of each path before the count.
    capture_log(fn ->
      for i <- 0..199 do
        {event, params} = gen.(i)
        _ = LiveEvents.check(event, params)
        _ = LiveEvents.check(event, params, @sub)
      end
    end)

    inputs = for i <- 0..999, do: gen.(i + 1_000)

    before = :erlang.system_info(:atom_count)

    capture_log(fn ->
      for {event, params} <- inputs do
        _ = LiveEvents.check(event, params)
        _ = LiveEvents.check(event, params, @sub)
      end
    end)

    assert :erlang.system_info(:atom_count) == before
  end

  # --- log helpers ----------------------------------------------------------------

  defp debug_logs(_context) do
    old = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: old) end)
    :ok
  end

  defp attach_log_probe(_context) do
    id = :mqtt_lens_live_events_test_log_probe
    :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
    :ok
  end

  defp probe_events(acc \\ []) do
    receive do
      {:log_probe, event} -> probe_events([event | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp denied_events do
    Enum.filter(probe_events(), fn event ->
      Map.get(event.meta, :event) == :authz_denied or event_text(event) =~ "authz_denied"
    end)
  end

  defp event_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)

  defp event_text(%{msg: {:report, report}}), do: inspect(report, limit: :infinity)

  defp event_text(%{msg: {format, args}}) do
    format |> :io_lib.format(args) |> IO.chardata_to_string()
  rescue
    _ -> inspect({format, args}, limit: :infinity)
  end

  # Text, message and metadata of one event.
  defp event_dump(event) do
    event_text(event) <>
      inspect(event.msg, limit: :infinity, printable_limit: :infinity) <>
      inspect(event.meta, limit: :infinity, printable_limit: :infinity)
  end
end

defmodule MqttLensWeb.LiveEventsTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
