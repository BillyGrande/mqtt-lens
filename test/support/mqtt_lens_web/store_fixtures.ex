defmodule MqttLensWeb.StoreFixtures do
  @moduledoc """
  Store and scope fixtures for the tests of the topic tree and `TopicsLive` (ml-dek.3).

  The Store has a registered name and named tables, so the tests that use
  `start_test_store/1` are not async. `test/test_helper.exs` stops the Store of the
  application, so the name is free.
  """

  alias MqttLens.Authz
  alias MqttLens.Authz.Role
  alias MqttLens.Store

  @group "/mqtt-lens/test"

  # A Store that evicts: the byte budget is at the floor of these limits
  # (architecture/resource-safety.md, "Startup checks of the limits").
  @small_topics 10
  @small_topic_bytes 64
  @small_payload_bytes 1_000

  @doc "Starts an empty `MqttLens.Store` that stops at the end of the test."
  def start_test_store(opts \\ []) do
    ExUnit.Callbacks.start_supervised!({Store, opts})
    :ok
  end

  @doc """
  Limits for `start_test_store/1`. The budget is so small that `fill_until_evicted!/1`
  makes the Store evict payloads.
  """
  def small_store_opts do
    row = Store.overhead_bytes()

    floor =
      @small_topics * (2 * row + 2 * @small_topic_bytes) +
        (row + @small_topic_bytes + @small_payload_bytes)

    [
      byte_budget: floor,
      max_topics: @small_topics,
      max_topic_bytes: @small_topic_bytes,
      max_payload_bytes: @small_payload_bytes
    ]
  end

  @doc "Stores one message and returns its entry. Options: `:retain` and `:qos`."
  def put_message!(topic, payload, opts \\ []) do
    {:ok, _seq} =
      Store.put(%{
        topic: topic,
        payload: payload,
        retain: Keyword.get(opts, :retain, false),
        qos: Keyword.get(opts, :qos, 0)
      })

    Store.last(topic)
  end

  @doc """
  Stores big payloads in topics below `prefix` until the Store evicts the payload of
  `topic` (the Store has the limits of `small_store_opts/0`). Returns the evicted entry.
  """
  def fill_until_evicted!(topic, prefix) do
    for n <- 1..(@small_topics - 1),
        do: put_message!("#{prefix}/#{n}", String.duplicate("f", @small_payload_bytes))

    %{evicted: true, payload: nil} = Store.last(topic)
  end

  @doc "A scope with one role that has the `allow` and `deny` filters."
  def scope(allow, deny \\ []) do
    {:ok, role} =
      Role.new(%{"name" => "viewer", "groups" => [@group], "allow" => allow, "deny" => deny})

    Authz.compile([role], [@group])
  end

  @doc "The scope, narrowed with a view filter."
  def narrow!(scope, filter) do
    {:ok, narrowed} = Authz.narrow(scope, filter)
    narrowed
  end
end
