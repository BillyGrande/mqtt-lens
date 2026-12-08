---
type: architecture
title: Supervision tree and data flow
description: Application supervisor children, the LiveView process model, and the data flow for one message.
status: draft
tags: [architecture, otp]
generated:
  by: claude-opus-5-5
  at: 2026-12-08T10:55:00Z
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
        ├─ Phoenix.PubSub
        └─ ingest supervisor (rest_for_one, no module of its own)
             ├─ MqttLens.Store        ETS ordered_set: topic tree, last value, history, byte budget
             ├─ MqttLens.Dispatcher   batches new messages every 250 ms → PubSub
             └─ MqttLens.Broker       emqtt client, subscribe-only, reconnect with backoff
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
  `GenServer.call` with the timeout `store_call_timeout_ms`, a fixed constant of **1 000 ms**.
  It returns `{:ok, seq}` or `{:dropped, :max_topics}`. The call gives back pressure to the
  `Broker`.
- `seq` comes from `System.unique_integer([:positive, :monotonic])`. Thus it is a positive
  integer that grows with each stored message and stays unique in the running node, also over
  a `Store` restart.
- `put/1` copies the topic and the payload with `:binary.copy/1`, cuts the payload to
  `max_payload_bytes`, writes the entry, applies `history_per_topic` and the byte budget.
- Reads run in the caller process and read ETS directly. They do not call the GenServer:
  - `Store.topics()`: the list of all topic names (binaries), sorted.
  - `Store.last(topic)`: the newest entry, or `nil`.
  - `Store.history(topic)`: the entries of the topic, newest first, at most
    `history_per_topic`.
  - `Store.stats()`: a map with `topics`, `entries`, `bytes` and `byte_budget`.
- A read with a non-binary topic returns `nil` or `[]`. It never raises.
- A read when the ETS table does not exist (the `Store` is not running or restarts) returns
  `nil`, `[]`, or for `stats()` a map with `topics: 0`, `entries: 0`, `bytes: 0` and the
  configured `byte_budget`. It never raises (for example it catches `ArgumentError` or uses
  `:ets.whereis/1`).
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
- When the `Dispatcher` starts (`init/1`), it broadcasts one `{:mqtt_lens, :resync}`. After a
  restart of the ingest supervisor children, the LiveViews thus reload their view from the
  new, empty store.
- Slow subscriber helpers, for the LiveView mailbox rule in
  [resource safety](/architecture/resource-safety.md) (T8). Both run in the caller process:
  - `Dispatcher.overloaded?()` is `true` when the `message_queue_len` of the caller is more
    than 50.
  - `Dispatcher.drain()` removes all `{:mqtt_lens, :batch, _}` and `{:mqtt_lens, :resync}`
    messages from the caller mailbox (`receive ... after 0`) and returns their count. The
    caller then reloads its view from the store (resync).

## Timeout and restart behavior

M6 depends on these three rules.

1. **`put/1` timeout.** The `Broker` catches the exit of `Store.put/1`. On `{:timeout, _}` it
   drops the message with reason `:store_timeout`. On `:noproc` (or another exit of the
   `Store`) it drops the message with reason `:store_down`. In both cases the `Broker` does not
   crash and does not reconnect. A late reply does not stay in the `Broker` mailbox
   (`GenServer.call` uses a process alias, OTP 24 and later).
2. **`Store` restart.** The ETS tables belong to the `Store` process, so a crash deletes all
   data. The ingest supervisor is `rest_for_one`: a `Store` crash restarts the `Dispatcher` and
   the `Broker` too. The new `Broker` connects and subscribes again, so the retained messages
   fill the new store. The new `Dispatcher` broadcasts `:resync` (see "Dispatcher").
3. **Reads during a restart.** Reads never raise when a table is missing (see "Store"). `seq`
   stays unique over the restart, so a LiveView never mixes an old and a new entry with the
   same `seq`.

## Start order

Under the application supervisor (one_for_one), `Phoenix.PubSub` starts before the ingest
supervisor. The ingest supervisor is a plain `Supervisor` child spec in
`MqttLens.Application` with `strategy: :rest_for_one`, no module of its own. Its children:
`Store`, then `Dispatcher`, then `Broker`. A crash of the `Broker` restarts only the `Broker`.
A crash of the `Dispatcher` restarts the `Dispatcher` and the `Broker`. `Broker`, `Store` and
`Dispatcher` set `:message_queue_data` to `:off_heap`. In the `:test` env the application does
not start the `Broker`. Integration tests start it with their own options.

# Citations

1. [Resource safety](/architecture/resource-safety.md)
2. [Broker ingest](/features/broker-ingest.md)
3. [Authorization](/features/authorization.md)
