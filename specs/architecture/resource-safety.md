---
type: architecture
title: BEAM resource safety
description: Store limits, process limits and atom safety.
status: draft
tags: [resource-safety, beam, dos]
generated:
  by: claude-sonnet-5-5
  at: 2026-12-09T00:06:30Z
x-mqttlens-source: docs/DESIGN.md §7.3-7.5
x-mqttlens-beads: [ml-mna.1, ml-mna.2, ml-mna.10]
---

# Store limits (T6)

| Limit | Default | When it is reached |
|---|---|---|
| Max topics | 50 000 | New topics are dropped. Metric + rate-limited log. |
| Max topic name length | 1 024 bytes | Message dropped. |
| Max stored payload | 256 KiB | Payload cut; original size kept. With MQTT 5 the broker does not send a packet above `max_packet_bytes` (see "Ingest byte bound"). |
| History per topic | 50 messages | Oldest dropped (ring buffer). |
| Total byte budget | 256 MiB | History of the least recently updated topics is dropped first. Then the payload of their last message is dropped; the entry stays with `evicted: true` (see "Byte budget rules"). |
| Dispatcher batch | 500 messages / 250 ms | Overflow → one `:resync` broadcast; LiveViews reload their view from the store. |

The pod memory limit is set above `2 × byte_budget` plus the VM baseline: one `byte_budget` for
the store and at most one `byte_budget` for the `Broker` mailbox (see "Ingest byte bound").

## Byte budget rules

- `overhead_bytes` is a fixed constant in the code: **384 bytes**. It is the ETS and term
  overhead of one ETS row (the row tuple, the key, the `Entry` struct, the binary references).
  It is not a `[limits]` key. An `Entry` with 9 fields in an ETS row is about 30 to 45 words
  (240 to 360 bytes on a 64-bit VM) before its binaries. The resource test of the store
  measures it (see "Store tests").
- The cost of one history entry is `overhead_bytes + byte_size(topic) + byte_size(stored payload)`.
  After budget step 2 the stored payload is `nil` and its size is 0.
- The cost of one topic row is `overhead_bytes + byte_size(topic)`.
- The store total is the sum of the cost of all topic rows and all history entries. Thus a
  flood of many small messages is in the budget too, not only big payloads.
- When a new message makes the total cost higher than `byte_budget`, the store evicts in two
  steps until the total is in the budget again:
  1. It drops history entries (not the last message) of the least recently updated topics.
  2. If that is not sufficient, it drops the **payload** of the last message of the least
     recently updated topics. The entry stays with its topic, size and time, and has
     `evicted: true` and `payload: nil`. The topic stays in the tree.
- The store never evicts the message that it writes now.
- Step 2 always ends with the total in the budget, because of the startup check below. After
  step 2 the cost that cannot be evicted is the topic rows and the last entries with no payload:
  at most `max_topics × (2 × overhead_bytes + 2 × max_topic_bytes)`.
- Step 2 is necessary because `max_topics × max_payload_bytes` (50 000 × 256 KiB = 12.5 GiB)
  is much more than the budget. Without step 2 the last messages alone can break the budget.
- A topic is never removed. When `max_topics` is reached, new topics are dropped until restart.

## Startup checks of the limits

`MqttLens.Config.Limits` stops startup (fail closed) with a clear error that names the keys and
the two values, if one of these checks fails:

1. Store floor: `byte_budget >= max_topics × (2 × overhead_bytes + 2 × max_topic_bytes) +
   (overhead_bytes + max_topic_bytes + max_payload_bytes)`. The first part is the cost that the
   store cannot evict. The second part is one new message with a full payload.
2. Ingest bound: `ingest_queue_max × max_packet_bytes <= byte_budget`.

`max_packet_bytes = max_payload_bytes + max_topic_bytes + packet_margin_bytes`.
`packet_margin_bytes` is a fixed constant in the code: **1 024 bytes**. It is for the fixed
header, the topic length, the packet identifier and the MQTT 5 properties.

Numbers for the defaults (recomputed for ml-mna.1 round 2):

| Value | Computation | Result |
|---|---|---|
| Store floor | 50 000 × (2 × 384 + 2 × 1 024) = 50 000 × 2 816 | 140 800 000 bytes |
| One new message | 384 + 1 024 + 262 144 | 263 552 bytes |
| Check 1: left side total | 140 800 000 + 263 552 | 141 063 552 bytes (about 134.5 MiB) |
| Check 1 result | 141 063 552 <= 268 435 456 | pass (127 371 904 bytes, about 121.5 MiB, stay for history) |
| `max_packet_bytes` | 262 144 + 1 024 + 1 024 | 264 192 bytes |
| Check 2 | 1 000 × 264 192 = 264 192 000 <= 268 435 456 | pass (margin 4 243 456 bytes) |
| Pod memory | 2 × 256 MiB + VM baseline | 512 MiB + VM baseline |

Example of a config that fails check 1: `max_topics = 1 000 000`, `max_topic_bytes = 1 024`,
`byte_budget = 268 435 456` (floor 2 816 000 000 bytes).

## Ingest byte bound

The `Broker` mailbox holds the full packets before the store cuts the payload. Thus its memory
is bounded in bytes as follows:

- MQTT 5.0: the CONNECT packet has the property Maximum Packet Size = `max_packet_bytes`. The
  broker does not send a bigger packet to the app (MQTT 5.0, 3.1.2.11.4). It drops the message
  for this client. Thus a message with a payload above about `max_payload_bytes` does not
  arrive. It is not stored and not cut.
- MQTT 3.1.1 has no such property. The emqtt frame parser is the hard limit: the adapter puts
  `:"Maximum-Packet-Size" => max_packet_bytes` (an atom key) into the emqtt `properties` option for both
  versions. emqtt 1.16.2 sets the parser `max_size` from this value (`init_parse_state/1`) and
  does not send properties with MQTT 3.1.1. A frame above `max_packet_bytes` gives
  `frame_too_large` and a disconnect ([broker ingest](/features/broker-ingest.md), concern 6).
  Thus no single packet in the `Broker` mailbox is bigger than `max_packet_bytes` plus its
  fixed header (at most 5 bytes; emqtt compares the remaining length), for both versions. Without the option the parser limit is 268 435 455 bytes, and check 2 does not
  hold.
- The `Broker` drops PUBLISH messages when its queue is longer than `ingest_queue_max`
  ([broker ingest](/features/broker-ingest.md), "Ingest checks"). Thus the mailbox holds at most
  about `ingest_queue_max × max_packet_bytes` bytes. Startup check 2 keeps this at or below
  `byte_budget`.
- The bound is soft: while the `Broker` waits in one `Store.put/1` call (at most
  `store_call_timeout_ms`, see [supervision tree](/architecture/supervision-tree.md)), the queue
  can grow above `ingest_queue_max`. See concern 3.

## `[limits]` table

The `[limits]` table of `mqtt-lens.toml` is optional. Each key is optional and has the default
of the table above. An unknown key, a non-integer value or a value out of range stops startup
(fail closed). `MqttLens.Config.Limits` validates it.

**As built (ml-mna.2, PR #63).** `MqttLens.Config.Limits` (`lib/mqtt_lens/config/limits.ex`)
validates the table and runs both startup checks.

- `load!(settings)` takes the parsed settings (string keys). A missing `[limits]` table gives
  the defaults. A `[limits]` value that is not a table stops startup.
- It returns a map with the 8 keys as atoms and the derived `max_packet_bytes`. Prod
  `config/runtime.exs` puts it in the app env key `:limits`.
- Only an integer in the range of the table is valid. A float, a string or a boolean stops
  startup. An unknown key is reported as a string, with no atom.
- All errors of the range and key rules are in one `MqttLens.Config.Error` message. The two
  startup checks run only when all values are valid. Their message names the keys and the two
  numbers, and says what to raise or lower.
- `overhead_bytes/0` (384) and `packet_margin_bytes/0` (1 024) are public functions of the
  module, so the `Store` and the tests use the same constants.
- Known gap: `load!/1` has no clause for a `settings` argument that is not a map; it raises
  `FunctionClauseError`, not `Config.Error` (ml-mna.2.4, ml-mna.10). In prod the caller always
  gives a map.

| Key | Default | Allowed range |
|---|---|---|
| `max_topics` | 50 000 | 1 to 1 000 000 |
| `max_topic_bytes` | 1 024 | 16 to 65 535 |
| `max_payload_bytes` | 262 144 (256 KiB) | 1 024 to 16 777 216 |
| `history_per_topic` | 50 | 1 to 1 000 |
| `byte_budget` | 268 435 456 (256 MiB) | 1 048 576 to 17 179 869 184 |
| `batch_max` | 500 | 1 to 10 000 |
| `batch_interval_ms` | 250 | 50 to 5 000 |
| `ingest_queue_max` | 1 000 | 100 to 1 000 000 |

`ingest_queue_max` is the limit of the `Broker` message queue ([broker ingest](/features/broker-ingest.md),
"Ingest checks"). The MQTT client delivers QoS 0 messages with no flow control, so without
this limit a fast publisher can make the `Broker` mailbox grow with no limit (T6). The default
is 1 000 (not 10 000), because of startup check 2.

## Telemetry events

The ingest path sends these `:telemetry` events. The metadata values are fixed atoms from the
code, never from external data. Prometheus export is in [observability](/architecture/observability.md).

| Event | Measurements | Metadata |
|---|---|---|
| `[:mqtt_lens, :ingest, :stored]` | `count`, `bytes` | none |
| `[:mqtt_lens, :ingest, :dropped]` | `count` | `reason`: `:queue_full`, `:topic_too_long`, `:topic_invalid`, `:max_topics`, `:store_timeout`, `:store_down` |
| `[:mqtt_lens, :store, :evicted]` | `entries`, `bytes` | `kind`: `:history`, `:payload` |
| `[:mqtt_lens, :dispatcher, :resync]` | `count` | none |
| `[:mqtt_lens, :broker, :connection]` | `count` | `state`: `:up`, `:down` |

The log event `store_limit` is rate-limited: at most one line per minute for each reason.

# Process limits (T6, T8)

- `:binary.copy/1` on every payload and topic that the store keeps. A slice of a large binary
  must not keep the full binary in memory.
- `Dispatcher.push/2` copies the topic with `:binary.copy/1` in the caller process, before the
  cast. The topic from emqtt is a sub-binary of the received packet (`emqtt_frame`
  `parse_utf8_string/1`), and PubSub shares binaries with each subscriber, it does not copy
  them. Without the copy each batch item keeps its full packet (up to `max_packet_bytes`) alive
  in the `Dispatcher` and in each LiveView mailbox (for example 500 × 264 192 bytes, about
  132 MB, for one batch). With the copy a batch holds only the topic bytes, and the memory of
  the batches is not in `byte_budget`.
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
3. **Ingest bound is soft.** While the `Broker` waits in one `Store.put/1` call, the queue can
   grow above `ingest_queue_max`. Example: 1 Gbit/s for the full `store_call_timeout_ms`
   (1 000 ms) is about 125 MB more. A normal `put/1` takes microseconds. Open: can the emqtt
   adapter use TCP back pressure (socket `{active, N}`) for a hard bound? ml-mna.5 checks the
   emqtt options.
4. **Retained burst at startup.** With `ingest_queue_max = 1 000`, a broker with many retained
   messages can fill the queue at subscribe. Then some retained messages are dropped
   (`:queue_full`) and their topics show only after the next publish. ml-mna.6 measures this
   with 20 000 topics. Options for the owner: a larger `byte_budget` with a larger
   `ingest_queue_max`, or a smaller default `max_payload_bytes` (for example 64 KiB gives
   `max_packet_bytes = 67 584` and allows `ingest_queue_max` up to 3 971).
5. **Big messages are not visible.** With MQTT 5 a message with a packet above
   `max_packet_bytes` does not arrive, so its topic does not show it. With MQTT 3.1.1 it gives a
   disconnect ([broker ingest](/features/broker-ingest.md), concern 6). Proposal: accept for the
   beta; the payload cut applies to packets near the limit. Owner confirms.

# Memory tests

The Broker tests (ml-mna.5) measure the full ingest path with a `Dispatcher` subscriber that
does not read: after a flood of 256 KiB payloads, `:erlang.memory(:binary)` after garbage
collection stays in the store budget plus the ingest bound, and each topic in the batches has
`:binary.referenced_byte_size(t) == byte_size(t)`.

# Store tests

The store resource tests (ml-mna.3) measure `overhead_bytes`: after a flood of small messages
(empty or 1-byte payloads, short topics), the ETS memory of the store tables
(`:ets.info(table, :memory)` × word size) is at most the counted total of the store. If the
measured value is bigger, the constant is wrong and the spec changes, not the test.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Broker ingest](/features/broker-ingest.md)
3. [Supervision tree](/architecture/supervision-tree.md)
