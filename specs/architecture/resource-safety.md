---
type: architecture
title: BEAM resource safety
description: Store limits, process limits and atom safety.
status: draft
tags: [resource-safety, beam, dos]
generated:
  by: claude-opus-5-5
  at: 2026-12-08T11:30:00Z
x-mqttlens-source: docs/DESIGN.md §7.3-7.5
x-mqttlens-beads: [ml-mna.1]
---

# Store limits (T6)

| Limit | Default | When it is reached |
|---|---|---|
| Max topics | 50 000 | New topics are dropped. Metric + rate-limited log. |
| Max topic name length | 1 024 bytes | Message dropped. |
| Max stored payload | 256 KiB | Payload cut; original size kept. |
| History per topic | 50 messages | Oldest dropped (ring buffer). |
| Total byte budget | 256 MiB | History of the least recently updated topics is dropped first. The last message stays. |
| Dispatcher batch | 500 messages / 250 ms | Overflow → one `:resync` broadcast; LiveViews reload their view from the store. |

The pod memory limit is set above the byte budget plus the VM baseline.

## Byte budget rules

- The cost of one stored message is `byte_size(topic) + byte_size(stored payload)`. The store
  counts the cost of every history entry. It does not count the ETS and term overhead.
- When a new message makes the total cost higher than `byte_budget`, the store evicts in two
  steps until the total is in the budget again:
  1. It drops history entries (not the last message) of the least recently updated topics.
  2. If that is not sufficient, it drops the **payload** of the last message of the least
     recently updated topics. The entry stays with its topic, size and time, and has
     `evicted: true` and `payload: nil`. The topic stays in the tree.
- The store never evicts the message that it writes now. A config where
  `byte_budget < max_payload_bytes + max_topic_bytes` stops startup, so one message always fits.
- Step 2 is necessary because `max_topics × max_payload_bytes` (50 000 × 256 KiB = 12.5 GiB)
  is much more than the budget. Without step 2 the last messages alone can break the budget.
- A topic is never removed. When `max_topics` is reached, new topics are dropped until restart.

## `[limits]` table

The `[limits]` table of `mqtt-lens.toml` is optional. Each key is optional and has the default
of the table above. An unknown key, a non-integer value or a value out of range stops startup
(fail closed). `MqttLens.Config.Limits` validates it.

| Key | Default | Allowed range |
|---|---|---|
| `max_topics` | 50 000 | 1 to 1 000 000 |
| `max_topic_bytes` | 1 024 | 16 to 65 535 |
| `max_payload_bytes` | 262 144 (256 KiB) | 1 024 to 16 777 216 |
| `history_per_topic` | 50 | 1 to 1 000 |
| `byte_budget` | 268 435 456 (256 MiB) | 1 048 576 to 17 179 869 184 |
| `batch_max` | 500 | 1 to 10 000 |
| `batch_interval_ms` | 250 | 50 to 5 000 |
| `ingest_queue_max` | 10 000 | 100 to 1 000 000 |

`ingest_queue_max` is the limit of the `Broker` message queue ([broker ingest](/features/broker-ingest.md),
"Ingest checks"). The MQTT client delivers QoS 0 messages with no flow control, so without
this limit a fast publisher can make the `Broker` mailbox grow with no limit (T6).

## Telemetry events

The ingest path sends these `:telemetry` events. The metadata values are fixed atoms from the
code, never from external data. Prometheus export is in [observability](/architecture/observability.md).

| Event | Measurements | Metadata |
|---|---|---|
| `[:mqtt_lens, :ingest, :stored]` | `count`, `bytes` | none |
| `[:mqtt_lens, :ingest, :dropped]` | `count` | `reason`: `:queue_full`, `:topic_too_long`, `:topic_invalid`, `:max_topics` |
| `[:mqtt_lens, :store, :evicted]` | `entries`, `bytes` | `kind`: `:history`, `:payload` |
| `[:mqtt_lens, :dispatcher, :resync]` | `count` | none |
| `[:mqtt_lens, :broker, :connection]` | `count` | `state`: `:up`, `:down` |

The log event `store_limit` is rate-limited: at most one line per minute for each reason.

# Process limits (T6, T8)

- `:binary.copy/1` on every payload and topic that the store keeps. A slice of a large binary
  must not keep the full binary in memory.
- LiveView processes set `Process.flag(:max_heap_size, %{size: <~64 MiB>, kill: true, error_logger: true})`.
  A runaway process dies; the browser reconnects.
- LiveView processes check `Process.info(self(), :message_queue_len)` when a batch arrives.
  Above 50 batches, they drop the queue and do a resync.
- `Broker`, `Store` and `Dispatcher` use `:message_queue_data, :off_heap`.
- The message list in the UI is a LiveView stream with `limit: 200`, so neither the server
  process nor the browser keeps all messages.

# Atom safety (T7)

- External data (topic names, payloads, JSON keys, config values, OIDC claims, event
  parameters) never becomes an atom.
- Banned: `String.to_atom/1`, `List.to_atom/1`, `:erlang.binary_to_atom/2`,
  `JSON`/`Jason` decoding with `keys: :atoms`.
- CI: Credo `Credo.Check.Warning.UnsafeToAtom` and Sobelow `DOS.StringToAtom` fail the build.
- A metric shows `:erlang.system_info(:atom_count)`. An alert fires if it grows after startup.

# Concerns and open questions

1. **Topics are never removed.** After `max_topics` new topics are dropped until restart. Open:
   is a topic eviction (for example topics with no message for N hours) necessary after the beta?
2. **Mailbox check is approximate.** `message_queue_len` counts all messages, not only batches.
   The LiveView limit of 50 uses this count. This is sufficient for T8.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Broker ingest](/features/broker-ingest.md)
3. [Supervision tree](/architecture/supervision-tree.md)
