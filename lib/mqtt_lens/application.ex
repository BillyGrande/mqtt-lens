defmodule MqttLens.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias MqttLens.Config.Limits
  alias MqttLens.Config.Publish

  @store_keys [
    :byte_budget,
    :max_payload_bytes,
    :max_topics,
    :max_topic_bytes,
    :history_per_topic
  ]

  @impl true
  def start(_type, _args) do
    # The stop of sending (features/publish.md, P2.7). It comes first.
    publish = Application.get_env(:mqtt_lens, :publish)
    :ok = Publish.check_start!(publish)

    # The log filter runs before the logger translator (T17). It is added only one time.
    :ok = MqttLens.LogFilter.install()

    broker = Application.get_env(:mqtt_lens, :broker)
    limits = Application.get_env(:mqtt_lens, :limits) || Limits.load!(%{})

    # The anonymous broker warning (T19) goes out before the ingest supervisor starts.
    MqttLens.Config.Broker.log_startup_warning(broker || %{})
    Publish.log_startup_warning(publish || %{}, broker || %{})

    children =
      [
        MqttLensWeb.Telemetry,
        {Phoenix.PubSub, name: MqttLens.PubSub},
        MqttLens.Auth.Sessions,
        MqttLens.Auth.Flows,
        # The socket slots of MqttLensWeb.LiveLimits (before the endpoint).
        {Registry, keys: :unique, name: MqttLensWeb.LiveLimits.Registry},
        # The shared topic trees of MqttLensWeb.TopicsLive (before the endpoint).
        MqttLensWeb.TopicTreeCache
      ] ++
        oidc_children() ++
        [
          # The rate limit buckets of /auth/* (T2). Idle buckets go after 5 min.
          {MqttLens.RateLimit, key_older_than: :timer.minutes(5)},
          ingest_spec(broker, limits)
        ] ++
        sending_children() ++
        publisher_children(broker) ++
        [
          # Start to serve requests, typically the last entry
          MqttLensWeb.Endpoint,
          MqttLensWeb.OpsEndpoint
        ]

    MqttLens.Config.log_startup_warning(%{
      insecure_http_issuer: Application.get_env(:mqtt_lens, :oidc_insecure_http_issuer, false),
      issuer_origin: Application.get_env(:mqtt_lens, :oidc_origin)
    })

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: MqttLens.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # The limits and the audit writer of sending (features/publish.md, P5.6 and P6.6), only with
  # enabled = true and before the send connection and the endpoint. They have their own
  # temporary supervisor: when it gives up after many failures, the app stays up, and each send
  # is then refused.
  defp sending_children do
    case Application.get_env(:mqtt_lens, :publish) do
      %{enabled: true} = publish ->
        rates = Map.take(publish, [:user_events_per_minute, :total_sends_per_minute])

        children = [
          {MqttLens.Publish.Limits, Map.to_list(rates)},
          %{id: MqttLens.Audit, start: {__MODULE__, :start_audit, []}}
        ]

        [
          %{
            id: MqttLens.SendingSupervisor,
            type: :supervisor,
            restart: :temporary,
            start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
          }
        ]

      _ ->
        []
    end
  end

  # The key is read here: the arguments of a child are in the reports of its supervisor. The
  # endpoint does not run yet, thus the value comes from the app env.
  @doc false
  def start_audit do
    endpoint = Application.fetch_env!(:mqtt_lens, MqttLensWeb.Endpoint)
    MqttLens.Audit.start_link(secret_key_base: Keyword.fetch!(endpoint, :secret_key_base))
  end

  # The send connection (features/publish.md, P3.1 and P3.2), only with enabled = true. It has
  # its own supervisor. That supervisor is temporary: when it gives up after many failures,
  # MqttLens.Supervisor does not restart it, so the failures never stop the app. Sends are then
  # refused with not_connected. :start_publisher can only switch the process off.
  # The value is read again here: after check_start!/1 the compiler of a release sees that
  # `publish` cannot have enabled: true, and it then warns about this code.
  defp publisher_children(broker) do
    with %{enabled: true} = publish <- Application.get_env(:mqtt_lens, :publish),
         true <- Application.get_env(:mqtt_lens, :start_publisher, true) != false do
      children = [{MqttLens.Publisher, publish: publish, broker: broker}]

      [
        %{
          id: MqttLens.PublisherSupervisor,
          type: :supervisor,
          restart: :temporary,
          start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
        }
      ]
    else
      _ -> []
    end
  end

  # The OIDC provider worker (ml-afc.4). Only when config/runtime.exs put the
  # checked [oidc] config into the app env (prod). Not in MIX_ENV=test: tests
  # start the worker with start_supervised.
  defp oidc_children do
    case Application.get_env(:mqtt_lens, :oidc) do
      %{issuer: issuer, insecure_http_issuer: insecure?} ->
        [{MqttLens.Auth.Oidc, issuer: issuer, insecure_http_issuer: insecure?}]

      _ ->
        []
    end
  end

  # The ingest supervisor (architecture/supervision-tree.md, "Start order"): Store, Dispatcher
  # and Broker with strategy :rest_for_one. A crash of the Store restarts the Dispatcher and the
  # Broker. The restart intensity is the OTP default (3 restarts in 5 s). The Broker is not
  # started when :start_broker is false (the :test env).
  defp ingest_spec(broker, limits) do
    store_opts = Map.to_list(Map.take(limits, @store_keys))
    dispatcher_opts = Map.to_list(Map.take(limits, [:batch_max, :batch_interval_ms]))

    broker_child =
      if Application.get_env(:mqtt_lens, :start_broker, true) do
        [
          {MqttLens.Broker,
           broker: broker, limits: limits, store: MqttLens.Store, dispatcher: MqttLens.Dispatcher}
        ]
      else
        []
      end

    children =
      [{MqttLens.Store, store_opts}, {MqttLens.Dispatcher, dispatcher_opts}] ++ broker_child

    %{
      id: MqttLens.IngestSupervisor,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [children, [strategy: :rest_for_one, name: MqttLens.IngestSupervisor]]}
    }
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    MqttLensWeb.Endpoint.config_change(changed, removed)
    MqttLensWeb.OpsEndpoint.config_change(changed, removed)
    :ok
  end
end
