defmodule MqttLensWeb.TopicTreeTest do
  @moduledoc """
  Tests of `MqttLensWeb.TopicTree` (ml-dek.3, criteria 2, 5 and 11).

  Specs: features/authorization.md ("Where the check runs": a node is listed only if the
  user can see at least one topic under it; counts include only the visible topics).

  Contract under test: `MqttLensWeb.TopicTree` (lib/mqtt_lens_web/live/topic_tree.ex) is
  pure. It has no process, reads no Store and logs nothing.

    * `children(topics, scope, prefix)` returns the direct child levels of `prefix`.
        - `topics` is a list of topic names (binaries) in any order, with no duplicates.
        - `scope` is a `MqttLens.Authz.Scope` (the current view scope). A topic counts
          only when `MqttLens.Authz.visible?/2` is true for it.
        - `prefix` is `nil` for the root of the tree, else the `node` of a tree node. The
          string `""` is not the root: it is the node of the empty first level (topic
          `"/a"`).
    * The result is a list of plain maps with exactly these keys:

        | key       | value |
        |-----------|-------|
        | `:level`  | the level name, not sanitized (a binary; it can be empty) |
        | `:node`   | the path of the node: its levels joined with `/` (a binary) |
        | `:count`  | the number of visible topics at or under the node, also the topic whose name is `node` itself (an integer, 1 or more) |
        | `:topic?` | `true` when `node` is itself the name of a visible topic |

    * The list is sorted by `:level` (byte order). Each level is in the list one time.
    * A prefix with no visible topic under it gives `[]`. The result is the same for a
      hidden prefix, a prefix that does not exist and a topic with no level under it. The
      topic whose name is `prefix` itself is not one of the children.
    * A prefix is compared with whole levels and with no wildcards.
    * `children/3` has no limit of the result. The limit of 500 children is a rule of the
      LiveView (see `MqttLensWeb.TopicsLiveTest`).
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import MqttLensWeb.StoreFixtures, only: [scope: 1, scope: 2, narrow!: 2]

  alias MqttLens.Authz
  alias MqttLens.Authz.Scope
  alias MqttLens.Authz.ScopeGenerators
  alias MqttLensWeb.TopicTree

  defp child(level, node, count, topic?),
    do: %{level: level, node: node, count: count, topic?: topic?}

  describe "children/3: shape and counts" do
    test "the root gives the first levels with the number of topics under each" do
      topics = ["events/login", "status", "telemetry/dev/hum", "telemetry/dev/temp"]

      assert TopicTree.children(topics, scope(["#"]), nil) == [
               child("events", "events", 1, false),
               child("status", "status", 1, true),
               child("telemetry", "telemetry", 2, false)
             ]
    end

    test "a prefix gives only its direct child levels, with the full path as node" do
      topics = ["t/dev/a/x", "t/dev/a/y", "t/dev/b", "t/prod/a", "u/dev/z"]

      assert TopicTree.children(topics, scope(["#"]), "t/dev") == [
               child("a", "t/dev/a", 2, false),
               child("b", "t/dev/b", 1, true)
             ]
    end

    test "a node that is a topic and a parent counts itself and has the topic flag" do
      topics = ["t/dev", "t/dev/a", "t/dev/b"]

      assert TopicTree.children(topics, scope(["#"]), "t") == [child("dev", "t/dev", 3, true)]
    end

    test "the topic of the prefix itself is not a child" do
      assert TopicTree.children(["t/dev", "t/dev/a"], scope(["#"]), "t/dev") ==
               [child("a", "t/dev/a", 1, true)]
    end

    test "no topics gives no children" do
      assert TopicTree.children([], scope(["#"]), nil) == []
      assert TopicTree.children([], scope(["#"]), "t") == []
    end
  end

  describe "children/3: order and level boundaries" do
    test "a sibling that sorts between a node and its child does not split the node" do
      # "a-b" sorts between "a" and "a/b", because "-" is before "/".
      topics = Enum.sort(["a", "a/b", "a-b", "a/c"])
      assert topics == ["a", "a-b", "a/b", "a/c"]

      assert TopicTree.children(topics, scope(["#"]), nil) ==
               [child("a", "a", 3, true), child("a-b", "a-b", 1, true)]
    end

    test "the order of the topics does not change the result" do
      topics = ["b/2", "a/1", "c", "b/1", "a/2/x"]
      expected = TopicTree.children(Enum.sort(topics), scope(["#"]), nil)

      assert Enum.map(expected, & &1.level) == ["a", "b", "c"]
      assert TopicTree.children(topics, scope(["#"]), nil) == expected
    end

    test "a prefix matches whole levels only" do
      topics = ["dev/a", "device/b", "de/c"]

      assert TopicTree.children(topics, scope(["#"]), "dev") == [child("a", "dev/a", 1, true)]
    end

    test "wildcards in a prefix have no meaning" do
      topics = ["t/dev/a", "t/prod/b"]

      for prefix <- ["#", "+", "t/#", "t/+", "+/dev"] do
        assert TopicTree.children(topics, scope(["#"]), prefix) == [], "prefix #{prefix}"
      end
    end
  end

  describe "children/3: empty levels" do
    test "the root is nil and the empty first level is the node \"\"" do
      topics = ["/a", "/b/c", "x"]

      assert TopicTree.children(topics, scope(["#"]), nil) ==
               [child("", "", 2, false), child("x", "x", 1, true)]

      assert TopicTree.children(topics, scope(["#"]), "") ==
               [child("a", "/a", 1, true), child("b", "/b", 1, false)]
    end

    test "empty levels in the middle and at the end keep their own node" do
      topics = ["a/", "a//b", "a/c"]

      assert TopicTree.children(topics, scope(["#"]), "a") ==
               [child("", "a/", 2, true), child("c", "a/c", 1, true)]

      assert TopicTree.children(topics, scope(["#"]), "a/") == [child("b", "a//b", 1, true)]
    end
  end

  describe "children/3: only visible topics (criteria 2 and 5)" do
    @topics [
      "$SYS/brokers/uptime",
      "events/dev/login",
      "events/dev/secrets",
      "events/dev/secrets/key",
      "internal/a",
      "telemetry/dev/temp"
    ]

    test "a topic that no allow filter matches gives no node" do
      assert TopicTree.children(@topics, scope(["telemetry/#"]), nil) ==
               [child("telemetry", "telemetry", 1, false)]
    end

    test "a topic that a deny filter matches gives no node and no count" do
      scope = scope(["events/#"], ["events/dev/secrets/#"])

      assert TopicTree.children(@topics, scope, nil) == [child("events", "events", 1, false)]

      assert TopicTree.children(@topics, scope, "events") == [
               child("dev", "events/dev", 1, false)
             ]

      assert TopicTree.children(@topics, scope, "events/dev") ==
               [child("login", "events/dev/login", 1, true)]
    end

    test "the topic flag is false when the topic of the node is hidden" do
      scope = scope(["a/#"], ["a/b"])

      assert TopicTree.children(["a/b", "a/b/c"], scope, "a") == [child("b", "a/b", 1, false)]
    end

    test "$SYS is a node only with an explicit allow filter" do
      nodes = fn scope -> for c <- TopicTree.children(@topics, scope, nil), do: c.node end

      assert nodes.(scope(["#"])) == ["events", "internal", "telemetry"]
      assert nodes.(scope(["#", "$SYS/#"])) == ["$SYS", "events", "internal", "telemetry"]
    end

    test "a view filter removes nodes and changes the counts" do
      topics = ["events/dev/a", "telemetry/dev/a", "telemetry/dev/b", "telemetry/prod/a"]
      narrowed = narrow!(scope(["#"]), "+/dev/#")

      assert TopicTree.children(topics, narrowed, nil) ==
               [child("events", "events", 1, false), child("telemetry", "telemetry", 2, false)]

      assert TopicTree.children(topics, narrowed, "telemetry") ==
               [child("dev", "telemetry/dev", 2, false)]
    end

    test "a hidden prefix, an unknown prefix and a topic with no child all give []" do
      scope = scope(["events/#"], ["events/dev/secrets/#"])

      for prefix <- [
            "events/dev/secrets",
            "internal",
            "$SYS",
            "$SYS/brokers",
            "does/not/exist",
            "events/dev/login",
            "",
            "/"
          ] do
        assert TopicTree.children(@topics, scope, prefix) == [], "prefix #{inspect(prefix)}"
      end
    end

    test "a scope with no role gives no node" do
      assert TopicTree.children(@topics, %Scope{}, nil) == []
      assert TopicTree.children(@topics, %Scope{}, "events") == []
    end
  end

  describe "children/3: property" do
    property "it is the same as a simple reference for random topics, scopes and prefixes" do
      check all(
              topics <- list_of(ScopeGenerators.topic(), max_length: 12),
              allow <- list_of(ScopeGenerators.filter(), min_length: 1, max_length: 3),
              deny <- list_of(ScopeGenerators.filter(), max_length: 1),
              max_runs: 300
            ) do
        topics = Enum.uniq(topics)
        scope = scope(allow, deny)

        for prefix <- [nil, "zz" | all_prefixes(topics)] do
          assert TopicTree.children(topics, scope, prefix) == reference(topics, scope, prefix)
        end
      end
    end
  end

  # Every node path of every topic, also of the topics that the scope hides.
  defp all_prefixes(topics) do
    topics
    |> Enum.flat_map(fn topic ->
      levels = String.split(topic, "/")
      for n <- 1..length(levels), do: levels |> Enum.take(n) |> Enum.join("/")
    end)
    |> Enum.uniq()
  end

  defp reference(topics, scope, prefix) do
    parent = if prefix == nil, do: [], else: String.split(prefix, "/")
    depth = length(parent)
    visible = Enum.filter(topics, &Authz.visible?(scope, &1))

    below =
      for topic <- visible,
          levels = String.split(topic, "/"),
          length(levels) > depth and Enum.take(levels, depth) == parent,
          do: Enum.at(levels, depth)

    for {level, count} <- below |> Enum.frequencies() |> Enum.sort() do
      node = Enum.join(parent ++ [level], "/")
      child(level, node, count, node in visible)
    end
  end
end
