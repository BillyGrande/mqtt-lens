---
type: architecture
title: BEAM resource safety
description: Store limits, process limits and atom safety.
status: draft
tags: [resource-safety, beam, dos]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-29T07:42:00Z
x-mqttlens-source: docs/DESIGN.md §7.3-7.5
x-mqttlens-beads: [ml-mna.1, ml-mna.2, ml-mna.3, ml-mna.10, ml-dek.5, ml-dek.4, ml-40j.9, ml-4by, ml-40j.10, ml-y05.35.2.1, ml-y05.35.2.2, ml-40j.11, ml-y05.35.3.2, ml-40j.16, ml-y05.35.2.3, ml-40j.19, ml-y05.35.2.5, ml-40j.20, ml-v86, ml-40j.21, ml-v7e.1, ml-v7e.2]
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

- `overhead_bytes` is a fixed constant in the code: **640 bytes** (owner decision 2026-12-09,
  concern 6). It is the ETS and term overhead of one ETS row (the row tuple, the key, the
  `Entry` struct, the binary references) plus the off-heap header of its refc binaries. It is
  not a `[limits]` key. An `Entry` with 9 fields in an ETS row is about 30 to 45 words (240 to
  360 bytes on a 64-bit VM) before its binaries. A topic or a payload above 64 bytes is a refc
  binary with about 60 bytes of header and allocator rounding outside ETS. The resource test of
  the store measures it (see "Store tests").
- The cost of one history entry is `overhead_bytes + byte_size(topic) + byte_size(stored payload)`.
  After budget step 2 the stored payload is `nil` and its size is 0.
- The cost of one topic row is `overhead_bytes + byte_size(topic)`. This cost also covers the
  rows of the topic in the eviction indexes (see "Eviction index").
- The topic row also keeps the total message count of the topic (owner decision 2026-12-12,
  D2, ml-dek.5; `Store.count/1` in [supervision tree](/architecture/supervision-tree.md)). The
  count is a small integer (an immediate term below 2^59 on a 64-bit VM). It adds one word
  (8 bytes) to the ETS row and no off-heap data. The cost rule of the topic row does not change:
  the measured topic row with its index row was 194 to 274 bytes, and the counted cost is
  640 + topic bytes (concern 6), so the spare bytes cover the new field.
- The store total is the sum of the cost of all topic rows and all history entries. Thus a
  flood of many small messages is in the budget too, not only big payloads.
- When a new message makes the total cost higher than `byte_budget`, the store evicts in two
  steps until the total is in the budget again:
  1. It drops history entries (not the last message) of the least recently updated topics.
  2. If that is not sufficient, it drops the **payload** of the last message of the least
     recently updated topics. The entry stays with its topic, size and time, and has
     `evicted: true` and `payload: nil`. The topic stays in the tree.
- The store never evicts the message that it writes now.
- The eviction stops when no candidate is left in the two eviction indexes. It never loops
  without end. With limits that pass startup check 1 this does not occur before the total is in
  the budget. If it occurs, `put/1` still returns `{:ok, seq}`.
- Step 2 always ends with the total in the budget, because of the startup check below. After
  step 2 the cost that cannot be evicted is the topic rows and the last entries with no payload:
  at most `max_topics × (2 × overhead_bytes + 2 × max_topic_bytes)`.
- Step 2 is necessary because `max_topics × max_payload_bytes` (50 000 × 256 KiB = 12.5 GiB)
  is much more than the budget. Without step 2 the last messages alone can break the budget.
- A topic is never removed. When `max_topics` is reached, new topics are dropped until restart.

## Eviction index

The store finds the least recently updated topics with two ETS tables of type `:ordered_set`
(ml-mna.1.18). It never scans all topics or all entries in `put/1`.

- **History index.** One row for each topic that has history entries other than its last
  message. The key is `{last_update_seq, topic}`. `last_update_seq` is the `seq` of the last
  message of the topic.
- **Payload index.** One row for each topic whose last message still has a payload (`payload`
  is not `nil` and its size is above 0). The key is `{last_update_seq, topic}`.
- A topic is in an index only while it is a candidate for that step. When a step removes the
  last candidate item of a topic, the store deletes the topic from that index.
- The message that `put/1` writes now (the current entry) is never a candidate. `put/1` does
  these steps in this sequence:
  1. It deletes the old key of the topic from the two indexes.
  2. It inserts the new key in the history index only if the topic has history entries other
     than the current entry. Step 1 of the eviction can then drop older history entries of
     this topic, but never the current entry, because the current entry is the last message.
  3. It runs the eviction (budget steps 1 and 2).
  4. After the eviction, it inserts the new key in the payload index if the current entry has
     a payload. Thus budget step 2 never sees the current entry.

  Each index change is O(log n) (n = number of topics). If the current entry is the only item
  that is left (possible only when check 1 does not hold, see concern 7), the eviction stops
  with no candidate, and `put/1` returns `{:ok, seq}`.
- Step 1 takes the first key of the history index (`:ets.first/1`) and drops the oldest history
  entry of that topic. Step 2 takes the first key of the payload index and drops that payload.
  The history entries of a topic are in an `:ordered_set` keyed by `{topic, seq}`, so the oldest
  entry of a topic is found in O(log n) too.
- Thus each evicted item costs O(log n), and one `put/1` costs O((1 + k) × log n), where k is the
  number of items that it evicts. Each put adds at most one history entry and one payload, and
  each item is evicted at most once, so k is 2 or less on average over many puts.
- The exact table layout is free, but these bounds are not. The resource test of the store
  checks them (see "Store tests").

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

Numbers for the defaults (recomputed for `overhead_bytes` 640, owner decision 2026-12-09):

| Value | Computation | Result |
|---|---|---|
| Store floor | 50 000 × (2 × 640 + 2 × 1 024) = 50 000 × 3 328 | 166 400 000 bytes |
| One new message | 640 + 1 024 + 262 144 | 263 808 bytes |
| Check 1: left side total | 166 400 000 + 263 808 | 166 663 808 bytes (about 158.9 MiB) |
| Check 1 result | 166 663 808 <= 268 435 456 | pass (101 771 648 bytes, about 97.1 MiB, stay for history) |
| `max_packet_bytes` | 262 144 + 1 024 + 1 024 | 264 192 bytes |
| Check 2 | 1 000 × 264 192 = 264 192 000 <= 268 435 456 | pass (margin 4 243 456 bytes) |
| Pod memory | 2 × 256 MiB + VM baseline | 512 MiB + VM baseline |

Example of a config that fails check 1: `max_topics = 1 000 000`, `max_topic_bytes = 1 024`,
`byte_budget = 268 435 456` (floor 3 328 000 000 bytes).

**Store floor check in `init/1` (decision for ml-mna.1.9).** The `Store` also does check 1 in
`init/1`, with its own `@overhead_bytes` and the limits of its start options. If the check
fails, `init/1` returns `{:stop, {:store_floor, floor, byte_budget}}` (two integers, no
external data). Then no `Store` process stays alive and the start result is as follows
(verified on OTP 28 and Elixir 1.20.5, ml-mna.3.1):

- A caller that traps exits gets `{:error, {:store_floor, floor, byte_budget}}` from
  `start_link/1`, and no `:EXIT` message stays in its mailbox.
- A linked caller that does not trap exits (for example an ExUnit test process) stops with the
  exit reason `{:store_floor, floor, byte_budget}` and does not get a return value.
- Under a supervisor the child start fails with the same reason. ExUnit `start_supervised/1`
  returns `{:error, {{:store_floor, floor, byte_budget}, child_info}}`.

The test of this check (ml-mna.3 criterion 7d) uses `start_supervised/1` and asserts the last
form. This
is defense in depth: in prod `Config.Limits` stops startup first, and the check in the `Store`
also stops a start with limits that a test or a later caller gives directly. Thus each test of
the store uses limits that pass check 1. The `Store` does not do check 2 (the `Store` does not
use `ingest_queue_max`).

The floor holds only if each stored topic has at most `max_topic_bytes` bytes. The `Broker`
drops a longer topic (`:topic_too_long`) before `put/1`. The `Store` does not check the topic
length again (concern 7).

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

**As built (ml-mna.2, PR #63).** `MqttLens.Config.Limits` (`lib/mqtt_lens/config/limits.ex`)
validates the table and runs both startup checks.

- `load!(settings)` takes the parsed settings (string keys). A missing `[limits]` table gives
  the defaults. A `[limits]` value that is not a table stops startup.
- It returns a map with the 8 keys as atoms and the derived `max_packet_bytes`. Prod
  `config/runtime.exs` puts it in the app env key `:limits`.
- Only an integer in the range of the table is valid. A float, a string or a boolean stops
  startup. An unknown key is reported as a string, with no atom.
- All errors of the range and key rules are in one `MqttLens.Config.Error` message. The two
  startup checks run only when all values are valid. Their message names the keys, their values
  and the limit, and says what to raise or lower.
- `overhead_bytes/0` (640, owner decision 2026-12-09; ml-mna.12 changes the code from 384)
  and `packet_margin_bytes/0` (1 024) are public functions of the
  module. The `Store` does not call `Config.Limits.overhead_bytes/0`. It has its own
  `@overhead_bytes` and a public `MqttLens.Store.overhead_bytes/0`. A test of ml-mna.6 checks
  that the two values are equal.
- A `settings` argument that is not a map gives `Config.Error` (ml-mna.10).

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

The log event `store_limit` is rate-limited: at most one line per minute for each reason. The
log event and the metrics are built (ml-y05.35.3.2, PR #145;
[observability](/architecture/observability.md), "Prometheus metrics").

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
- LiveView processes set `Process.flag(:max_heap_size, %{size: <~64 MiB>, kill: true, error_logger: true, include_shared_binaries: true})`.
  The binaries that the process refers to count too, because the frames of waiting events are
  binaries outside the heap. A runaway process dies; the browser reconnects.
- The JSON view fits in this limit: `Display.json` stops its output at the display limit and
  works with a heap limit of 32 MiB for each permitted source (ml-v86, PR #183;
  [web security](/features/web-security.md), "JSON view: memory limit").
- LiveView processes check `Process.info(self(), :message_queue_len)` when a batch arrives.
  Above 50 batches, they drop the queue and do a resync.
- A LiveView with more than 100 waiting messages stops at its next event (see "Limit of the
  waiting events").
- `Broker`, `Store` and `Dispatcher` use `:message_queue_data, :off_heap`.
- As built (ml-v7e.1, PR #189): the rows that wait for the highlight of updated topics are a set
  of at most 500 rows for each page. At the maximum, more rows are dropped. A kept row is a copy
  (`:binary.copy/1`). Thus one `highlight` event has at most 500 nodes. The page sends at most
  one such event for each tree interval (`tree_interval_ms`). While the highlight is off, a
  batch adds nothing to the set ([routes](/features/routes.md), "Highlight of updated topics").
- The message list in the UI is a LiveView stream with `limit: 200`, so neither the server
  process nor the browser keeps all messages.
- As built (ml-dek.4, PR #119, and ml-y05.35.2.5, PR #180): `TopicsLive` sets the heap limit
  (64 MiB, in words) on each connected mount, also on a socket that is above a socket limit.
  Such a socket has no `Dispatcher` or `Broker` status subscription and reads no `Store` data.
  The static render runs in the HTTP request process
  and has no limit; it takes its tree from the shared cache. The mailbox check is `Dispatcher.overloaded?/0` at each batch and
  at each `:resync` (ml-y05.35.2.3), then `Dispatcher.drain/0` and one resync. A paused page
  drops each batch and `:resync` and does not do the check.
- As built (ml-40j.9, PR #137): the public endpoint accepts at most 800 connections and a
  WebSocket message in fragments of at most 65 536 bytes. The numbers and the memory reason are
  in [web security](/features/web-security.md), "Request limits".
- As built (ml-4by, PR #136): the release has a fixed port table (`ERL_MAX_PORTS`, default
  65536; [deployment](/architecture/deployment.md), "Pod and release security").

## Limit of the waiting events (as built, ml-y05.35.2.1, PR #140)

- Before an event runs, the event hook of `MqttLensWeb.LiveLimits` reads the length of the
  mailbox. With more than 100 waiting messages, the app logs `rate_limited` with the `sub` and
  `limit=live_events`, with no value of an event, and stops the LiveView process. The event
  does not run. The client connects again.
- This applies to each event of a connected LiveView, also to an ignored one. It does not use
  the clock. The count has all messages, so also the batches of the `Dispatcher`.
- The limit is a constant in the code, not a config value.
- Reason for 100: a key that repeats sends about 30 events per second, so a normal user can
  have some tens of events that wait behind slow ones.
- Memory reason, for a pod limit of 1 GiB: a waiting event keeps its WebSocket frame of at
  most 64 KiB, so 100 frames are 6.25 MiB, and 25 MiB for the 4 sockets of one session. More
  frames can arrive while one event runs. For this, the heap limit of `TopicsLive` (64 MiB,
  binaries included) is the limit in bytes: 256 MiB for 4 sockets.
- One user, over all sessions (ml-y05.35.2.5): by default the limit of a user permits 8 counted
  sockets ([web security](/features/web-security.md), "Request limits"). So the waiting frames
  are 50 MiB, and the heap limit gives at most 8 x 64 MiB = 512 MiB.
- Residual: a socket that is not counted has the same heap limit, but it is not in these
  numbers. Only the connection limit of the public endpoint (800) limits the number of these
  sockets.
- Test: `test/mqtt_lens_web/live_limits_mailbox_test.exs`.

## Shared topic trees (as built, ml-y05.35.2.2, PR #142)

- `MqttLensWeb.TopicTreeCache` keeps at most 32 MiB and 256 results. The size of a result is
  `:erlang.external_size/1` of its key and its tree. The oldest result goes first. The newest
  result always stays, also when it alone is above 32 MiB, so that the calls that wait for it
  share its build.
- The builds run one at a time in the cache process. After a build the process runs a garbage
  collection, so the list of all topic names does not stay until the next build.
- A page does not hold the full list of topic names. It holds only its tree
  ([routes](/features/routes.md), "TopicsLive").

# Atom safety (T7)

- External data (topic names, payloads, JSON keys, config values, OIDC claims, event
  parameters) never becomes an atom.
- Banned: `String.to_atom/1`, `List.to_atom/1`, `:erlang.binary_to_atom/2`,
  `JSON`/`Jason` decoding with `keys: :atoms`.
- CI: Credo `Credo.Check.Warning.UnsafeToAtom` and Sobelow `DOS.StringToAtom` fail the build.
- The metric `mqtt_lens_vm_atoms` shows `:erlang.system_info(:atom_count)`. An alert on growth
  after startup is work of the deployment. This repo has no alert rule.

# Concerns and open questions

1. **Topics are never removed.** After `max_topics` new topics are dropped until restart. Open:
   is a topic eviction (for example topics with no message for N hours) necessary after the beta?
2. **Mailbox check is approximate.** `message_queue_len` counts all messages, not only batches.
   The LiveView limits of 50 (batches) and 100 (events) use this count. This is sufficient for
   T8.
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

   **Measured (ml-mna.14, PR #107; EMQX 6.2.2 with its default limits). This concern stays open:
   the options are a decision of the owner.**
   - The first runs gave only about 1 300 Store topics with no `:queue_full` drop. The cause was
     the publish rate limit of the EMQX retainer (`retainer.max_publish_rate`, default
     1 000/s). The test published faster. EMQX accepted each PUBLISH, did not retain most of the
     messages (log: `retain_failed_for_rate_exceeded_limit`) and gave the publisher no error.
     Thus there was no burst of 20 001 retained messages. The app stored each message that EMQX
     retained.
   - The 9a test now publishes the retained messages at 800/s and asserts that EMQX retains all
     20 001. It asserts the full account: Store topics + app drops (all reasons) + EMQX
     `delivery.dropped` = 20 001 retained messages.
   - With `ingest_queue_max = 1 000`, the app stored all 20 001 topics and had no `:queue_full`
     drop. EMQX delivered the retained messages at its default delivery rate (about 1 000/s),
     and the `Broker` mailbox held at most 64 messages in 2 probe runs (a sample each 10 ms).
   - Limit of this evidence: it does not show the behavior with a broker that has no delivery
     limit, or a much higher one. With such a broker the queue can still fill.
5. **Big messages are not visible.** With MQTT 5 a message with a packet above
   `max_packet_bytes` does not arrive, so its topic does not show it. With MQTT 3.1.1 it gives a
   disconnect ([broker ingest](/features/broker-ingest.md), concern 6). Proposal: accept for the
   beta; the payload cut applies to packets near the limit. Owner confirms.
6. **Closed (owner decision 2026-12-09, option (a)): `overhead_bytes` is 640 in `Store` and
   `Config.Limits`.** Background (ml-mna.1.10): 384 was too small for off-heap binaries. A topic
   or a payload above 64 bytes is a refc binary. ETS holds only a reference to it. The binary
   data and its header (about 60 bytes for each binary, with allocator rounding) are in
   `:erlang.memory(:binary)`, not in the ETS memory. The architect measured one possible
   layout on OTP 28 (64-bit; history `:ordered_set` keyed by `{topic, seq}` with the `Entry`
   struct as value, one topic row, one index row; 5 000 topics × 20 entries):

   | Topic / payload bytes | ETS bytes per entry | Off-heap bytes per entry | Real per entry | Counted per entry (`overhead_bytes` 384) | Counted per entry (`overhead_bytes` 640) |
   |---|---|---|---|---|---|
   | 8 / 1 (heap binaries) | 352 | 0 | 352 | 393 | 649 |
   | 65 / 65, topic copy for each put | 472 | 256 | 728 | 514 | 770 |
   | 65 / 65, one topic copy for each topic | 472 | 134 | 606 | 514 | 770 |
   | 100 / 100, topic copy for each put | 472 | 320 | 792 | 584 | 840 |
   | 1 024 / 1 024, topic copy for each put | 472 | 2 160 | 2 632 | 2 432 | 2 688 |

   A topic row with its index row was 194 to 274 bytes (counted: 384 + topic bytes), so the
   topic rows have spare bytes, but the entries do not. With the defaults and 65-byte topics and
   payloads, the budget holds about 522 000 entries, and the real memory is about 380 MB in
   place of 256 MiB. The real per-entry overhead in this layout is about 600 bytes. Options for
   the owner: (a) raise `overhead_bytes` to 640 in `Store` and `Config.Limits` (the default
   floor becomes 50 000 × (2 × 640 + 2 × 1 024) + 640 + 1 024 + 262 144 = 166 663 808 bytes,
   check 1 still passes); (b) add a fixed binary overhead (for example 64 bytes) to the cost of
   each binary above 64 bytes; (c) also keep one topic copy for each topic and use it in all
   entries of the topic. The refc measurement in "Store tests" fails with 384 in this layout.
   Decision: option (a). `overhead_bytes` is 640 in `MqttLens.Store` and in
   `MqttLens.Config.Limits` (ml-mna.12 changes `Config.Limits`; ml-mna.6 checks that both are
   equal). With 640 the counted cost of a 100 / 100 entry is 840 bytes (measured real: 792), and
   of a 65 / 65 entry 770 bytes (measured real: 728). The default floor is 166 663 808 bytes
   (see "Startup checks of the limits"). The margin is small (about 6 % for 100 / 100 with a
   topic copy for each put). Thus the `Store` must not keep more than one topic copy and one
   payload copy for each entry.
7. **The `Store` does not check the topic length.** The store floor holds only for topics of
   at most `max_topic_bytes` bytes. The `Broker` checks this before `put/1`. Open: must
   `put/1` also drop a longer topic (a new return value)? Proposal: no for the beta, the `Broker`
   is the only caller of `put/1`.

# Memory tests

The Broker tests (ml-mna.5) measure the full ingest path with a `Dispatcher` subscriber that
does not read: after a flood of 256 KiB payloads, `:erlang.memory(:binary)` after garbage
collection stays in the store budget plus the ingest bound, and each topic in the batches has
`:binary.referenced_byte_size(t) == byte_size(t)`.

# Store tests

The store resource tests (ml-mna.3) measure `overhead_bytes` two times. If a measured value
is bigger than the counted total, the constant or the cost rule is wrong and the spec changes
(owner decision), not the test.

1. Heap binaries: after a flood of small messages (1-byte payloads, 8-byte topics), the ETS
   memory of the store tables (`:ets.info(table, :memory)` × word size) is at most the counted
   total (`stats().bytes`).
2. Refc binaries (ml-mna.1.10): after a flood of messages with 100-byte topics and 100-byte
   payloads, the ETS memory of the store tables plus the growth of `:erlang.memory(:binary)`
   (after garbage collection of the test process and the `Store`) is at most the counted total.
   See concern 6.

The tests also check the eviction cost (ml-mna.1.18) with a count that does not depend on the
time: the reductions of the `Store` process for the same number of puts at the budget, with
`max_topics` 50 000 and with `max_topics` 1 000. A scan of all topics makes the first count
about 50 times bigger. O(log n) eviction keeps the two counts near each other.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Broker ingest](/features/broker-ingest.md)
3. [Supervision tree](/architecture/supervision-tree.md)
