defmodule MqttLens.PublishSetup do
  @moduledoc """
  Shared helpers of the tests of `MqttLens.Publish` (ml-orl.7). The contract of the module is in
  the moduledoc of `MqttLens.PublishChecksTest`, that of the limits in
  `MqttLens.Publish.LimitsTest`.

  `start_world/1` starts the real parts of a send with their registered names: the limits, the
  audit writer (with a test device) and the send connection (with the fake MQTT client). The
  sessions are those of the application.
  """

  import ExUnit.Callbacks
  import MqttLens.PublisherSetup

  alias MqttLens.Audit
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Authz.Role
  alias MqttLens.Publish.Draft
  alias MqttLens.Publish.Limits
  alias MqttLens.Publisher
  alias MqttLens.TestAuditDevice, as: Device
  alias MqttLensWeb.ConnCase

  @secret String.duplicate("publish-setup-secret-", 4)
  @burst 10

  @doc "The number of events that a full bucket permits (P5.2, P5.3)."
  def burst, do: @burst

  @doc "The value of `secret_key_base` of the audit writer."
  def secret, do: @secret

  @doc """
  Start the parts of a send. Options:

    * `:publish`: changes of the app env `:publish` (`nil`: no value).
    * `:publisher`: options of `MqttLens.Publisher`, or `:off`.
    * `:device`: the mode of the audit device, or `:off` for no audit writer.
    * `:limits`: options of `MqttLens.Publish.Limits`, or `:off`.

  Returns `%{device: pid, clock: clock, publisher: pid, client: pid}`. The clock of the limits
  stands still, thus no bucket fills in a test that does not change it. The audit line of the
  `rate_limited` refusals comes after 100 ms.
  """
  def start_world(opts \\ []) do
    config = put_publish(Keyword.get(opts, :publish, []))
    clock = :atomics.new(1, signed: true)
    # The monotonic clock of the VM is usually negative.
    :atomics.put(clock, 1, -5_000_000)

    %{clock: clock}
    |> Map.merge(start_limits(Keyword.get(opts, :limits, []), clock))
    |> Map.merge(start_audit(Keyword.get(opts, :device, :ok)))
    |> Map.merge(start_connection(Keyword.get(opts, :publisher, []), config))
  end

  # The filter permits more than one topic, so that each check can fail alone.
  defp put_publish(changes) do
    old = Application.fetch_env(:mqtt_lens, :publish)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:mqtt_lens, :publish, value)
        :error -> Application.delete_env(:mqtt_lens, :publish)
      end
    end)

    default = publish_config(:option_a, allowed_topics: ["lab/test/+/set"])
    value = if changes, do: Map.merge(default, Map.new(changes))
    Application.put_env(:mqtt_lens, :publish, value)
    default
  end

  defp start_limits(:off, _clock), do: %{}

  defp start_limits(opts, clock) do
    defaults = [
      user_events_per_minute: 20,
      total_sends_per_minute: 30,
      clock: fn -> :atomics.get(clock, 1) end
    ]

    child = {Limits, Keyword.merge(defaults, opts)}
    %{limits: start_supervised!(child, id: :limits, restart: :temporary)}
  end

  defp start_audit(:off), do: %{}

  defp start_audit(mode) do
    device = start_supervised!({Device, mode})
    opts = [device: device, secret_key_base: @secret, rate_limited_window_ms: 100]
    start_supervised!({Audit, opts}, id: :audit, restart: :temporary)
    %{device: device}
  end

  defp start_connection(:off, _config) do
    start_fake()
    %{}
  end

  defp start_connection(opts, config) do
    start_fake()
    publisher = start_publisher(Keyword.merge([publish: config], opts))
    {client, _opts} = await_up(&Publisher.status/0)
    %{publisher: publisher, client: client}
  end

  @doc "Move the clock of the limits."
  def advance(%{clock: clock}, ms), do: :atomics.add(clock, 1, ms)

  @doc "A permission to send with the given `publish` and `deny` filters."
  def scope(publish \\ ["lab/test/+/set"], deny \\ []) do
    {:ok, role} =
      Role.new(%{
        "name" => "lab-tester",
        "groups" => ["/testers"],
        "allow" => [],
        "deny" => deny,
        "publish" => publish
      })

    PublishScope.compile([role], ["/testers"])
  end

  @doc """
  A new session with a permission to send and an open window. Returns `{page, token}`. `page`
  has the assigns of the LiveView that `MqttLensWeb.Auth.on_mount/4` makes.
  """
  def sender(attrs \\ %{}) do
    attrs =
      Map.merge(
        %{roles: ["lab-tester"], publish_scope: scope(), send_window_ms: 900_000},
        Map.new(attrs)
      )

    token = ConnCase.create_session!(attrs)
    {:ok, session} = Sessions.lookup(token)
    on_exit(fn -> Sessions.delete(token) end)

    page = %{
      current_user: Map.take(session, [:sub, :email, :name, :roles]),
      session_ref: session.session_ref,
      send_access: fn -> Sessions.send_access(token) end
    }

    {page, token}
  end

  @doc "The page of `sender/1`."
  def page(attrs \\ %{}), do: attrs |> sender() |> elem(0)

  @doc "A page with a different `send_access`."
  def page_with(send_access), do: %{page() | send_access: send_access}

  @doc "A draft that is made now, with no event for the limits."
  def draft(changes \\ %{}) do
    values = %{
      id: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
      topic: topic(),
      payload: "on",
      made_at: System.monotonic_time(:millisecond)
    }

    struct!(Draft, Map.merge(values, Map.new(changes)))
  end

  @doc "Confirm a draft with its own ID."
  def confirm(page, draft), do: MqttLens.Publish.confirm(page, draft.id, draft)

  @doc "Use all tokens of a user."
  def empty_user(sub), do: for(_ <- 1..@burst, do: :ok = Limits.take_user(sub))

  @doc "Use all tokens of the full app."
  def empty_total, do: for(_ <- 1..@burst, do: :ok = Limits.take_total())

  @doc "The audit lines until now, as maps."
  def lines(%{device: device}), do: device |> Device.writes() |> Enum.map(&JSON.decode!/1)

  @doc "Wait for `count` audit lines, then a short time for one line too many."
  def await_lines(world, count) do
    wait_until(fn -> length(lines(world)) >= count end)
    Process.sleep(50)
    lines(world)
  end

  @doc "The time of `fun` in ms, and its result."
  def timed(fun), do: :timer.tc(fun, :millisecond)
end
