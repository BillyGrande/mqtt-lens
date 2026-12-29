defmodule MqttLens.ConfigPublishTest do
  @moduledoc """
  The `[publish]` table and its startup checks (ml-orl.3, criteria 1 and 4).

  Spec: features/publish.md, section 2 (the key table, P2.1 to P2.4).

  Contract under test:

    * `MqttLens.Config.Publish.load!(settings, secrets_dir)` takes all settings and returns a
      map with `enabled`, `anonymous`, `username`, `password` (a 0-arity function or `nil`),
      `client_id`, `allowed_topics`, `send_window_minutes`, `require_fresh_login`,
      `max_payload_bytes`, `user_events_per_minute` and `total_sends_per_minute`. On a problem
      it raises `MqttLens.Config.Error` in the format of the other loaders: a headline, then one
      line `  - <error>` for each error. With `enabled = true` it always raises: see
      `MqttLens.ConfigPublishStopTest`.
    * `MqttLens.Config.Publish.load_past_stop!(settings, secrets_dir)` is the same without the
      stop of P2.7. It is only in a test build. The tests of `enabled = true` use it here. They
      need no broker.
    * `MqttLens.Config.load!/2` does the check of P2.1, because the text names the role.

  Not async: the tests set `HOSTNAME` and capture the log.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import MqttLens.PublishSettings, only: [settings: 2, write_secrets!: 2, put: 4, drop: 3]

  alias MqttLens.Authz
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Config
  alias MqttLens.Config.Publish
  alias MqttLens.Config.Startup

  @moduletag :tmp_dir

  setup do
    saved = System.get_env("HOSTNAME")
    System.put_env("HOSTNAME", "pod-1")

    on_exit(fn ->
      if saved, do: System.put_env("HOSTNAME", saved), else: System.delete_env("HOSTNAME")
    end)
  end

  # The error lines. Neither the error nor the log has a secret value.
  defp errors(fun) do
    {error, log} = with_log(fn -> assert_raise(Config.Error, fun) end)
    message = Exception.message(error)

    for {name, value} <- MqttLens.PublishSettings.secrets(), text <- [message, log] do
      refute text =~ value, "an error or a log line has the content of #{name}"
    end

    assert ["invalid configuration:" | lines] = String.split(message, "\n")

    for line <- lines do
      assert "  - " <> error = line
      error
    end
  end

  defp off(settings), do: put(settings, "publish", "enabled", false)

  # Settings with only `enabled = false` and the given keys.
  defp table(dir, table) do
    :option_a |> settings(dir) |> Map.put("publish", Map.merge(%{"enabled" => false}, table))
  end

  # --- the key table ------------------------------------------------------------------------

  describe "values and defaults" do
    test "option A: the defaults, with no username and no password", %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)

      assert Publish.load_past_stop!(settings(:option_a, dir), dir) == %{
               enabled: true,
               anonymous: true,
               username: nil,
               password: nil,
               client_id: "lens-read-pub",
               allowed_topics: ["lab/test/a/set"],
               send_window_minutes: 15,
               require_fresh_login: false,
               max_payload_bytes: 4096,
               user_events_per_minute: 20,
               total_sends_per_minute: 30
             }
    end

    test "option B: the second broker user and its password", %{tmp_dir: dir} do
      write_secrets!(dir, :option_b)
      config = Publish.load_past_stop!(settings(:option_b, dir), dir)

      assert %{enabled: true, anonymous: false, username: "lens-send-user"} = config
      assert config.allowed_topics == ["lab/test/+/set"]
      # As mqtt_password: the text without the white space at its ends, in a function.
      assert is_function(config.password, 0)
      assert config.password.() == "marker-publish-password"

      for text <- [inspect(config), "~p" |> :io_lib.format([config]) |> to_string()] do
        refute text =~ "marker-publish-password"
      end
    end

    test "each value of the file is in the result, at both ends of its range", %{tmp_dir: dir} do
      write_secrets!(dir, :option_b)

      for {key, min, max} <- [
            {"send_window_minutes", 1, 60},
            {"max_payload_bytes", 1, 16_384},
            {"user_events_per_minute", 2, 120},
            {"total_sends_per_minute", 1, 600}
          ],
          value <- [min, max] do
        config = :option_b |> settings(dir) |> put("publish", key, value)
        assert Publish.load_past_stop!(config, dir)[String.to_existing_atom(key)] == value
      end

      config =
        :option_b
        |> settings(dir)
        |> put("publish", "client_id", "lens-send")
        |> put("publish", "require_fresh_login", true)

      assert %{client_id: "lens-send", require_fresh_login: true} =
               Publish.load_past_stop!(config, dir)
    end

    test "the default client ID is the read ID, cut to 60 bytes, and -pub", %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)
      a = settings(:option_a, dir)
      sixty = String.duplicate("a", 60)

      for {read, send} <- [{sixty, sixty <> "-pub"}, {sixty <> "bcde", sixty <> "-pub"}] do
        config = put(a, "broker", "client_id", read)
        assert Publish.load_past_stop!(config, dir).client_id == send
      end

      # Also when the read ID is a default: it has the host name.
      config = drop(a, "broker", "client_id")
      assert Publish.load_past_stop!(config, dir).client_id == "mqtt-lens-pod-1-pub"
    end

    test "option B permits 32 filters, option A 16 topic names", %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)
      File.mkdir!(Path.join(dir, "b"))
      write_secrets!(Path.join(dir, "b"), :option_b)

      for {mode, secrets_dir, count} <- [
            {:option_a, dir, 16},
            {:option_b, Path.join(dir, "b"), 32}
          ] do
        topics = for i <- 1..count, do: "lab/#{i}/set"
        config = mode |> settings(dir) |> put("publish", "allowed_topics", topics)
        assert Publish.load_past_stop!(config, secrets_dir).allowed_topics == topics
      end
    end
  end

  describe "an unknown key, a wrong type or a value out of range" do
    @bad %{
      "enabled" => ["true", 1, ["x"]],
      "anonymous" => ["false", 0],
      "username" => ["", String.duplicate("u", 257), "a\nb", <<255>>, 5, true],
      "client_id" => ["", "a b", "a.b", String.duplicate("c", 65), 5],
      "allowed_topics" => [
        "lab/a",
        true,
        [5],
        [""],
        ["lab/#"],
        ["#"],
        ["+/set"],
        ["$SYS/a"],
        ["lab/a+"],
        ["lab/ok", "lab/#"],
        for(i <- 1..33, do: "lab/#{i}")
      ],
      "send_window_minutes" => [0, 61, -1, 15.0, "15", true],
      "require_fresh_login" => ["true", 1],
      "max_payload_bytes" => [0, 16_385, 1.5, "4096"],
      "user_events_per_minute" => [1, 121, 20.0, "20"],
      "total_sends_per_minute" => [0, 601, 30.0, "30"]
    }

    for {key, values} <- @bad do
      @key key
      @values values

      test "publish.#{key} stops the start, also with enabled = false", %{tmp_dir: dir} do
        write_secrets!(dir, :option_b)

        for value <- @values do
          off = table(dir, %{@key => value})
          assert [line] = errors(fn -> Publish.load!(off, dir) end), inspect(value)
          assert line =~ ~r/\bpublish\.#{@key}\b/

          # `enabled` itself is not `true` here, so the second part is for the other keys.
          if @key != "enabled" do
            on = :option_b |> settings(dir) |> put("publish", @key, value)
            lines = errors(fn -> Publish.load_past_stop!(on, dir) end)
            assert Enum.any?(lines, &(&1 =~ ~r/\bpublish\.#{@key}\b/)), inspect(value)
          end
        end
      end
    end

    test "an unknown key stops the start and its value is not in the text", %{tmp_dir: dir} do
      write_secrets!(dir, :option_b)

      for key <- ["allowed_topic", "password", "qos", "retain"] do
        off = table(dir, %{key => "marker-publish-password"})
        assert [line] = errors(fn -> Publish.load!(off, dir) end)
        assert line =~ "publish.#{key}"
      end
    end

    test "a publish key that is not a table stops the start", %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)

      for value <- [true, "on", 5, ["lab/a"]] do
        config = :option_a |> settings(dir) |> Map.put("publish", value)
        assert [line] = errors(fn -> Publish.load!(config, dir) end)
        assert line =~ "publish"
        assert Enum.any?(errors(fn -> Startup.load!(config, dir) end), &(&1 =~ "publish"))
      end
    end
  end

  # --- P2.1 and P2.2 ------------------------------------------------------------------------

  describe "P2.1: no [publish] table" do
    test "a role with a publish list stops the start with one clear line", %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)
      config = :option_a |> settings(dir) |> Map.delete("publish")

      assert [line] = errors(fn -> Startup.load!(config, dir) end)
      assert line =~ "lab-tester"
      assert line =~ ~r/\bpublish\b/
    end

    test "with no publish list, or an empty one, the app starts and sending is off",
         %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)
      config = :option_a |> settings(dir) |> Map.delete("publish")
      [role] = config["roles"]

      for role <- [Map.delete(role, "publish"), Map.put(role, "publish", [])] do
        assert %{publish: %{enabled: false}} =
                 Startup.load!(Map.put(config, "roles", [role]), dir)
      end
    end
  end

  describe "P2.2: enabled = false" do
    test "the app starts, also with publish lists, and no user can send", %{tmp_dir: dir} do
      write_secrets!(dir, :option_b)
      config = off(settings(:option_b, dir))

      assert %{publish: %{enabled: false}, app: %{roles: [_] = roles}} =
               Startup.load!(config, dir)

      topic = "lab/test/a/set"
      assert PublishScope.permits?(PublishScope.compile(roles, ["/lab-testers"]), topic) == false
      # Reading does not change.
      assert Authz.visible?(Authz.compile(roles, ["/lab-testers"]), topic)
    end

    test "with enabled = true the roles keep their publish lists", %{tmp_dir: dir} do
      write_secrets!(dir, :option_b)
      assert %{roles: roles} = Config.load!(settings(:option_b, dir), dir)

      assert PublishScope.permits?(
               PublishScope.compile(roles, ["/lab-testers"]),
               "lab/test/a/set"
             )
    end

    test "a table with only enabled = false is sufficient", %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)
      assert %{enabled: false} = Publish.load!(table(dir, %{}), dir)
    end

    # The start with a publish list needs an EXPLICIT `enabled = false`.
    test "no enabled key and a role with a publish list stop the start with one clear line",
         %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)
      a = settings(:option_a, dir)
      [role] = a["roles"]

      for table <- [%{}, %{"anonymous" => true}, Map.delete(a["publish"], "enabled")] do
        config = Map.put(a, "publish", table)
        assert [line] = errors(fn -> Startup.load!(config, dir) end), inspect(table)
        assert line =~ "lab-tester"
        assert line =~ ~r/\bpublish\.enabled\b/
        refute line =~ "lab/test"

        # The list of the role is the reason, not the table.
        for role <- [Map.delete(role, "publish"), Map.put(role, "publish", [])] do
          assert %{publish: %{enabled: false}} =
                   Startup.load!(Map.put(config, "roles", [role]), dir)
        end
      end
    end

    # "Empty" and "not valid for the mode" are a combination of P2.3, thus only for
    # `enabled = true`.
    test "an empty allowed_topics or one that is not valid for the mode starts",
         %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)
      a = settings(:option_a, dir)
      [role] = a["roles"]
      no_list = Map.put(a, "roles", [Map.delete(role, "publish")])

      for topics <- [[], ["lab/+/set"], for(i <- 1..17, do: "lab/#{i}/set")],
          anonymous <- [true, false],
          {name, config} <- [
            {"enabled = false", off(a)},
            {"no enabled key", drop(no_list, "publish", "enabled")}
          ] do
        config =
          config
          |> put("publish", "allowed_topics", topics)
          |> put("publish", "anonymous", anonymous)

        text = "#{name}, anonymous = #{anonymous}, #{length(topics)} topics"

        assert %{publish: %{enabled: false} = publish, app: %{roles: roles}} =
                 Startup.load!(config, dir)

        assert publish.allowed_topics == topics, text
        scope = PublishScope.compile(roles, ["/lab-testers"])
        assert PublishScope.permits?(scope, "lab/test/a/set") == false, text
      end
    end

    # The rules of P1.2 and the limit of 32 are not a rule of a mode. The test of the bad
    # values has the case `enabled = false`.
    test "with no enabled key a filter that is not valid, or 33 filters, stop the start",
         %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)

      for topics <- [["lab/#"], ["+/set"], ["$SYS/a"], for(i <- 1..33, do: "lab/#{i}")] do
        config = :option_a |> settings(dir) |> Map.put("publish", %{"allowed_topics" => topics})
        assert [line] = errors(fn -> Publish.load!(config, dir) end), inspect(topics)
        assert line =~ ~r/\bpublish\.allowed_topics\b/
      end
    end

    test "a role with a filter that breaks P1.2 stops the start", %{tmp_dir: dir} do
      write_secrets!(dir, :option_b)
      config = off(settings(:option_b, dir))
      [role] = config["roles"]

      for filter <- ["filtertoken/#", "+/filtertoken", "$filtertoken/a"] do
        bad = Map.put(config, "roles", [Map.put(role, "publish", [filter])])
        assert [line] = errors(fn -> Startup.load!(bad, dir) end)
        assert line =~ "lab-tester"
        assert line =~ ~r/\bpublish\b/
        refute line =~ "filtertoken"
      end
    end
  end

  # --- P2.3 ---------------------------------------------------------------------------------

  # A valid mode, one change of the settings and of the secret files, and a text of the error.
  # Each case is one fault, thus one error line.
  defp combination(1, dir) do
    b = settings(:option_b, dir)
    [role] = b["roles"]

    [
      {"no role", :option_b, Map.delete(b, "roles"), []},
      {"no list", :option_b, Map.put(b, "roles", [Map.delete(role, "publish")]), []},
      {"an empty list", :option_b, Map.put(b, "roles", [Map.put(role, "publish", [])]), []}
    ]
  end

  defp combination(2, dir) do
    a = settings(:option_a, dir)
    user = put(a, "broker", "username", "lens-read-user")
    password = [{"mqtt_password", {:file, "marker-read-password"}}]

    [
      {"broker.anonymous = false", :option_a, put(user, "broker", "anonymous", false), password},
      {"no broker.anonymous", :option_a, drop(user, "broker", "anonymous"), password}
    ]
  end

  defp combination(3, dir) do
    a = settings(:option_a, dir)

    [{"a username", :option_a, put(a, "publish", "username", "lens-send-user"), []}] ++
      for {name, entry} <- [
            {"a password", {:file, "marker-publish-password"}},
            {"an empty password file", {:file, ""}},
            {"a password folder", :folder},
            {"a broken password link", :broken_link}
          ] do
        {name, :option_a, a, [{"mqtt_publish_password", entry}]}
      end
  end

  defp combination(4, dir) do
    b = settings(:option_b, dir)

    [{"no username", :option_b, drop(b, "publish", "username"), []}] ++
      for {name, entry} <- [
            {"no password", :none},
            {"an empty password", {:file, " \n"}},
            {"a password folder", :folder},
            {"a broken password link", :broken_link},
            {"a password above 1 MiB", {:file, String.duplicate("p", 1_048_577)}}
          ] do
        {name, :option_b, b, [{"mqtt_publish_password", entry}]}
      end
  end

  defp combination(5, dir) do
    b = settings(:option_b, dir)
    [{"the same user", :option_b, put(b, "publish", "username", "lens-read-user"), []}]
  end

  defp combination(6, dir) do
    b = settings(:option_b, dir)
    no_read_id = drop(b, "broker", "client_id")
    # The cut of this read ID to 60 bytes and `-pub` give the same ID again.
    ends_with_pub = String.duplicate("a", 60) <> "-pub"

    [
      {"two equal values", :option_b, put(b, "publish", "client_id", "lens-read"), []},
      {"the default of the read ID", :option_b,
       put(no_read_id, "publish", "client_id", "mqtt-lens-pod-1"), []},
      {"the default of the send ID", :option_b, put(b, "broker", "client_id", ends_with_pub), []}
    ]
  end

  defp combination(7, dir) do
    a = settings(:option_a, dir)
    b = settings(:option_b, dir)
    seventeen = for i <- 1..17, do: "lab/#{i}/set"

    [
      {"missing (A)", :option_a, drop(a, "publish", "allowed_topics"), []},
      {"missing (B)", :option_b, drop(b, "publish", "allowed_topics"), []},
      {"empty (A)", :option_a, put(a, "publish", "allowed_topics", []), []},
      {"empty (B)", :option_b, put(b, "publish", "allowed_topics", []), []},
      {"a wildcard (A)", :option_a, put(a, "publish", "allowed_topics", ["lab/+/set"]), []},
      {"17 topics (A)", :option_a, put(a, "publish", "allowed_topics", seventeen), []}
    ]
  end

  defp combination(8, dir) do
    for mode <- [:option_a, :option_b] do
      {"#{mode}", mode, mode |> settings(dir) |> put("oidc", "insecure_http_issuer", true), []}
    end
  end

  defp combination(9, dir) do
    b = settings(:option_b, dir)

    [
      {"broker.tls = false", :option_b, put(b, "broker", "tls", false), []},
      {"no broker.tls", :option_b, drop(b, "broker", "tls"), []}
    ]
  end

  # Runs `fun` for each case of a combination, with its own folder for the secret files.
  defp each_case(number, dir, fun) do
    write_secrets!(dir, :option_b)

    for {{name, mode, settings, files}, i} <- Enum.with_index(combination(number, dir)) do
      secrets_dir = Path.join(dir, "case-#{i}")
      File.mkdir!(secrets_dir)
      write_secrets!(secrets_dir, mode)

      for {file, entry} <- files do
        path = Path.join(secrets_dir, file)
        File.rm(path)
        make_entry(path, entry)
      end

      fun.(name, settings, secrets_dir)
    end
  end

  defp make_entry(_path, :none), do: :ok
  defp make_entry(path, {:file, content}), do: File.write!(path, content)
  defp make_entry(path, :folder), do: File.mkdir!(path)
  defp make_entry(path, :broken_link), do: File.ln_s!(path <> ".missing", path)

  describe "P2.3: with enabled = true the combination" do
    for {number, title, text} <- [
          {1, "no role with a publish list", ~S"\brole.*\bpublish\b|\bpublish\b.*\brole"},
          {2, "publish.anonymous without broker.anonymous", ~S"\bbroker\.anonymous\b"},
          {3, "publish.anonymous with a username or a password",
           ~S"\bpublish\.username\b|\bmqtt_publish_password\b"},
          {4, "no username or no valid password",
           ~S"\bpublish\.username\b|\bmqtt_publish_password\b"},
          {5, "publish.username equal to broker.username", ~S"\bpublish\.username\b"},
          {6, "one client ID for the two connections", ~S"\bpublish\.client_id\b"},
          {7, "allowed_topics missing, empty or not valid for the mode",
           ~S"\bpublish\.allowed_topics\b"},
          {8, "oidc.insecure_http_issuer", ~S"\boidc\.insecure_http_issuer\b"},
          {9, "a second broker user without TLS", ~S"\bbroker\.tls\b"}
        ] do
      @number number
      @text text

      test "#{number} stops the start: #{title}", %{tmp_dir: dir} do
        each_case(@number, dir, fn name, settings, secrets_dir ->
          lines = errors(fn -> Publish.load_past_stop!(settings, secrets_dir) end)
          assert [line] = lines, name
          assert line =~ Regex.compile!(@text), "#{name}: #{line}"

          # The usual loader gives the same error, not only the stop.
          assert line in errors(fn -> Publish.load!(settings, secrets_dir) end), name
        end)
      end

      # P2.2: turning sending off is one change.
      test "#{number} starts with enabled = false: #{title}", %{tmp_dir: dir} do
        each_case(@number, dir, fn name, settings, secrets_dir ->
          assert %{enabled: false} = Publish.load!(off(settings), secrets_dir), name
        end)
      end
    end

    test "two faults give two lines", %{tmp_dir: dir} do
      write_secrets!(dir, :option_b)

      config =
        :option_b
        |> settings(dir)
        |> put("broker", "tls", false)
        |> put("publish", "username", "lens-read-user")

      assert [_, _] = errors(fn -> Publish.load_past_stop!(config, dir) end)
    end

    test "a different table that is missing or wrong is a Config.Error, not a crash",
         %{tmp_dir: dir} do
      write_secrets!(dir, :option_b)
      b = settings(:option_b, dir)

      for table <- ["broker", "oidc", "roles"], value <- [:none, 5, "x", [5]] do
        config = if value == :none, do: Map.delete(b, table), else: Map.put(b, table, value)
        assert [_ | _] = errors(fn -> Startup.load!(config, dir) end)
      end
    end
  end

  # --- P2.4 ---------------------------------------------------------------------------------

  describe "P2.4: broker.anonymous = true" do
    test "alone it does not turn sending on", %{tmp_dir: dir} do
      write_secrets!(dir, :option_a)
      a = settings(:option_a, dir)
      [role] = a["roles"]
      no_table = a |> Map.delete("publish") |> Map.put("roles", [Map.delete(role, "publish")])
      assert %{publish: %{enabled: false}} = Startup.load!(no_table, dir)

      # And with enabled = true it is not the opt-in for an anonymous send connection.
      no_opt_in = drop(a, "publish", "anonymous")
      assert [_ | _] = errors(fn -> Publish.load_past_stop!(no_opt_in, dir) end)
    end

    test "with a second broker user and TLS it is valid", %{tmp_dir: dir} do
      write_secrets!(dir, :option_b)
      File.rm!(Path.join(dir, "mqtt_password"))

      config =
        :option_b
        |> settings(dir)
        |> drop("broker", "username")
        |> put("broker", "anonymous", true)

      assert %{enabled: true, anonymous: false, username: "lens-send-user"} =
               Publish.load_past_stop!(config, dir)
    end
  end
end
