---
type: architecture
title: Supervision tree and data flow
description: Application supervisor children, the LiveView process model, and the data flow for one message.
status: draft
tags: [architecture, otp]
generated:
  by: claude-opus-5-5
  at: 2026-12-08T11:30:00Z
x-mqttlens-source: docs/DESIGN.md §3
x-mqttlens-beads: [ml-mna.1]
---

# Supervision tree

The request path above the supervisor is in [architecture overview](/architecture/overview.md).

```
   └─ Application supervisor (one_for_one)
        ├─ MqttLens.Auth.Sessions     ETS: SHA-256(token) → session; sweeper
        ├─ MqttLens.Auth.Flows        ETS: login flow state (TTL 5 min)
        ├─ MqttLens.Auth.Oidc         oidcc provider worker (discovery + JWKS cache)
        ├─ MqttLens.RateLimit         Hammer (ETS backend)
        ├─ MqttLens.Store             ETS ordered_set: topic tree, last value, history, byte budget
        ├─ MqttLens.Broker            emqtt client, subscribe-only, reconnect with backoff
        ├─ MqttLens.Dispatcher        batches new messages every 250 ms → PubSub
        └─ Phoenix.PubSub
                 │
                 ▼
        one LiveView process per browser tab
          filters each batch by role + current view, then pushes a diff
```

# Data flow for one message

1. `Broker` receives a PUBLISH. It does the ingest checks (mailbox, topic length, topic form;
   [broker ingest](/features/broker-ingest.md)).
2. `Store` copies the binaries (`:binary.copy/1`, [resource safety](/architecture/resource-safety.md)),
   cuts the payload, writes the last value and the history entry, and applies the limits.
3. `Dispatcher` adds `{topic, seq}` to the current batch. Every 250 ms it broadcasts the batch
   (max 500 messages; if more, it sends `:resync` instead).
4. Each LiveView filters the batch with its compiled role matcher and its view filter.
   It updates the page with a LiveView stream (`phx-update="stream"`, with a `limit`).

# Store and Dispatcher interface

M6 (`TopicsLive`) uses only the functions in this section. All limits come from the `[limits]`
table ([resource safety](/architecture/resource-safety.md)). Each process takes its limits as
start options, so tests can use small limits.

## Store

- `MqttLens.Store` is a GenServer. It owns its ETS tables (`:protected`,
  `read_concurrency: true`). It is the only writer, so the byte budget stays consistent.
- `Store.put(%{topic: binary, payload: binary, retain: boolean, qos: 0..2})` is a
  `GenServer.call`. It returns `{:ok, seq}` or `{:dropped, :max_topics}`. `seq` is a positive
  integer. It grows with each stored message and is unique in the running node. The call gives
  back pressure to the `Broker`.
- `put/1` copies the topic and the payload with `:binary.copy/1`, cuts the payload to
  `max_payload_bytes`, writes the entry, applies `history_per_topic` and the byte budget.
- Reads run in the caller process and read ETS directly. They do not call the GenServer:
  - `Store.topics()`: the list of all topic names (binaries), sorted.
  - `Store.last(topic)`: the newest entry, or `nil`.
  - `Store.history(topic)`: the entries of the topic, newest first, at most
    `history_per_topic`.
  - `Store.stats()`: a map with `topics`, `entries`, `bytes` and `byte_budget`.
- A read with a non-binary topic returns `nil` or `[]`. It never raises.
- Entry: `%MqttLens.Store.Entry{topic, payload, size, truncated, evicted, retain, qos, seq,
  received_at}`. `size` is the original payload size. `truncated` is `true` when the payload
  was cut. `evicted` is `true` and `payload` is `nil` after budget step 2. `received_at` is
  `System.system_time(:millisecond)`.
- The store does not check access. The caller checks `Authz.visible?/2` before it reads or
  shows data ([authorization](/features/authorization.md)).

## Dispatcher

- `MqttLens.Dispatcher` is a GenServer. `Dispatcher.push(topic, seq)` is a `GenServer.cast`.
- It keeps the items of the current batch in order. Every `batch_interval_ms` it broadcasts on
  the `Phoenix.PubSub` topic `"mqtt_lens:messages"`:
  - `{:mqtt_lens, :batch, [{topic, seq}]}` with at most `batch_max` items, oldest first, or
  - `{:mqtt_lens, :resync}` if more than `batch_max` items arrived in the interval. It then
    sends no batch for that interval and keeps no items of it.
  - Nothing if no item arrived.
- A batch carries no payload. A subscriber reads the payload from the store if it shows it.
  Thus one broadcast to many LiveViews does not copy payloads into each process.
- `Dispatcher.subscribe()` subscribes the calling process.
- Slow subscriber helpers, for the LiveView mailbox rule in
  [resource safety](/architecture/resource-safety.md) (T8). Both run in the caller process:
  - `Dispatcher.overloaded?()` is `true` when the `message_queue_len` of the caller is more
    than 50.
  - `Dispatcher.drain()` removes all `{:mqtt_lens, :batch, _}` and `{:mqtt_lens, :resync}`
    messages from the caller mailbox (`receive ... after 0`) and returns their count. The
    caller then reloads its view from the store (resync).

## Start order

`Store`, then `Dispatcher`, then `Broker` (one_for_one). `Broker`, `Store` and `Dispatcher`
set `:message_queue_data` to `:off_heap`. In the `:test` env the application does not start
the `Broker`. Integration tests start it with their own options.

# Citations

1. [Resource safety](/architecture/resource-safety.md)
2. [Broker ingest](/features/broker-ingest.md)
3. [Authorization](/features/authorization.md)
