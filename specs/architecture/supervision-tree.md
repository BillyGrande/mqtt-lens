---
type: architecture
title: Supervision tree and data flow
description: Application supervisor children, the LiveView process model, and the data flow for one message.
status: draft
tags: [architecture, otp]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
x-mqttlens-source: docs/DESIGN.md §3
x-mqttlens-beads: [ml-mna.1, ml-mna.3, ml-afc.5, ml-afc.5.1, ml-mna.6, ml-mna.1.12, ml-dek, ml-dek.5, ml-afc.11, ml-dek.6, ml-y05.35.2.2, ml-40j.11, ml-y05.35.3.2, ml-y05.35.3.3, ml-e68, ml-40j.16, ml-40j.18, ml-226, ml-afc.5.7, ml-40j.19, ml-rre, ml-40j.20, ml-v7e.1, ml-v7e.2, ml-orl.6, ml-orl.5, ml-orl.17, ml-orl.7, ml-orl.18]
---

# Supervision tree

The request path above the supervisor is in [architecture overview](/architecture/overview.md).

```
   └─ Application supervisor (one_for_one), children in start order
        ├─ MqttLensWeb.Telemetry
        ├─ Phoenix.PubSub             name MqttLens.PubSub
        ├─ MqttLens.Auth.Sessions     ETS: SHA-256(token) → session; sweeper
        ├─ MqttLens.Auth.Flows        ETS: login flow state (TTL 5 min)
        ├─ MqttLensWeb.LiveLimits.Registry   socket slots of the LiveView limits
        ├─ MqttLensWeb.TopicTreeCache        shared topic trees of TopicsLive
        ├─ MqttLens.Auth.Oidc         oidcc provider worker (only when :oidc env is set)
        ├─ MqttLens.RateLimit         hammer ETS buckets of /auth/*
        ├─ MqttLens.IngestSupervisor  (rest_for_one, no module of its own)
        │    ├─ MqttLens.Store        ETS ordered_set: topic tree, last value, history, byte budget
        │    ├─ MqttLens.Dispatcher   batches new messages every 250 ms → PubSub
        │    └─ MqttLens.Broker       emqtt client, subscribe-only, reconnect with backoff
        │                          (not started when :start_broker is false)
        ├─ MqttLens.SendingSupervisor    (one_for_one, temporary, only with publish.enabled = true)
        │    ├─ MqttLens.Publish.Limits  limits of sending
        │    └─ MqttLens.Audit           writer of the audit lines of sending
        ├─ MqttLens.PublisherSupervisor  (one_for_one, temporary, only with publish.enabled = true)
        │    └─ MqttLens.Publisher   send connection; only MqttLens.Publish uses it
        ├─ MqttLensWeb.Endpoint       :4000
        └─ MqttLensWeb.OpsEndpoint    :9090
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
3. `Dispatcher.push/2` copies the topic (`:binary.copy/1`) and adds `{topic, seq}` to the
   current batch. Every 250 ms it broadcasts the batch
   (max 500 messages; if more, it sends `:resync` instead).
4. Each LiveView filters the batch with its compiled role matcher and its view filter.
   It updates the page with a LiveView stream (`phx-update="stream"`, with a `limit`).
5. While the highlight of updated topics is on (ml-v7e.1, PR #189), the LiveView keeps the tree
   row of each visible topic of the batch. At the next tree tick, after the tree build, it
   sends the rows as one `highlight` event to the browser. This reads nothing from the `Store`.
   A resync has no list of topics, so it adds no row and lights up nothing. Rows that wait
   from earlier batches stay ([routes](/features/routes.md), "Highlight of updated topics").

# Store and Dispatcher interface

M6 (`TopicsLive`) uses only the functions in this section. All limits come from the `[limits]`
table ([resource safety](/architecture/resource-safety.md)). Each process takes its limits as
start options, so tests can use small limits.

## Store

- `MqttLens.Store` is a GenServer. It owns its ETS tables (`:protected`,
  `read_concurrency: true`). It is the only writer, so the byte budget stays consistent.
- As built (ml-dek.5, PR #122): the row of a topic in the topics table is
  `{topic, last_update_seq, entry_count, message_count}`.
- `init/1` does startup check 1 (store floor) with its own `@overhead_bytes` and the limits of
  its start options. If the check fails, `init/1` returns
  `{:stop, {:store_floor, floor, byte_budget}}` and no `Store` process stays alive. A caller
  that traps exits gets `{:error, {:store_floor, floor, byte_budget}}` from `start_link/1`. A
  linked caller that does not trap exits stops with that reason. ExUnit `start_supervised/1`
  returns `{:error, {{:store_floor, floor, byte_budget}, child_info}}`
  ([resource safety](/architecture/resource-safety.md), "Startup checks of the limits").
- `Store.put(%{topic: binary, payload: binary, retain: boolean, qos: 0..2})` is a
  `GenServer.call` with the timeout `store_call_timeout_ms`, a fixed constant of **1 000 ms**.
  It returns `{:ok, seq}` or `{:dropped, :max_topics}`. The call gives back pressure to the
  `Broker`.
- `seq` comes from `System.unique_integer([:positive, :monotonic])`. Thus it is a positive
  integer that grows with each stored message and stays unique in the running node, also over
  a `Store` restart.
- A read can run between the table writes of a `put/1`. `put/1` inserts the new entry and then
  drops the oldest one, so `last/1` is not `nil` for a known topic. The table can hold one
  entry more than `history_per_topic` for a short time. `history/1` reads at most
  `history_per_topic` entries (the meta row `history_per_topic`). `last/1` is one table call
  (ml-226).
- `put/1` copies the topic and the payload with `:binary.copy/1`, cuts the payload to
  `max_payload_bytes`, writes the entry, applies `history_per_topic` and the byte budget.
  It finds the topics to evict with the two eviction indexes (`:ordered_set` keyed by
  `{last_update_seq, topic}`), so each evicted item costs O(log n) and `put/1` never scans all
  topics ([resource safety](/architecture/resource-safety.md), "Eviction index").
- `Store` has a catch-all `handle_call` that stops with `:unexpected_call`, so an unknown call
  does not make a `function_clause` crash report with the call arguments ("Crash reports
  (T17)"). The `handle_cast` and `handle_info` catch-alls drop the message without a log.
- Reads run in the caller process and read ETS directly. They do not call the GenServer:
  - `Store.topics()`: the list of all topic names (binaries), sorted.
  - `Store.topics_version()` (as built, ml-y05.35.2.2, PR #142): `{reference of this Store
    start, number of topics}`. It changes when a topic is added or when the `Store` starts
    again. A topic is never removed.
  - `Store.last(topic)`: the newest entry, or `nil`.
  - `Store.history(topic)`: the entries of the topic, newest first, at most
    `history_per_topic`.
  - `Store.stats()`: a map with `topics`, `entries`, `bytes` and `byte_budget`.
  - `Store.count(topic)`: the total message count of the topic, a non-negative integer (owner
    decision 2026-12-12, D2, ml-dek.5). It is the number of `put/1` calls that stored a message
    for the topic since this `Store` process started. Eviction and `history_per_topic` do not
    make it smaller. A `put/1` that returns `{:dropped, _}` does not count. The topic row keeps
    the count as one more integer field. A `Store` restart sets all counts to 0, because the
    `Store` makes new ETS tables in `init/1`.
- A read with a non-binary topic returns `nil` or `[]`, and `count/1` returns `0`. It never
  raises. `count/1` returns `0` for an unknown topic too.
- A read when the ETS table does not exist (the `Store` is not running or restarts) returns
  `nil`, `[]`, `0` for `count/1`, `nil` for `topics_version/0`, or for `stats()` a map with `topics: 0`, `entries: 0`,
  `bytes: 0` and the configured `byte_budget`. It never raises (for example it catches `ArgumentError` or uses
  `:ets.whereis/1`).
- Entry: `%MqttLens.Store.Entry{topic, payload, size, truncated, evicted, retain, qos, seq,
  received_at}`. `size` is the original payload size. `truncated` is `true` when the payload
  was cut. `evicted` is `true` and `payload` is `nil` after budget step 2. `received_at` is
  `System.system_time(:millisecond)`.
- The store does not check access. The caller checks `Authz.visible?/2` before it reads or
  shows data ([authorization](/features/authorization.md)).

## Dispatcher

- `MqttLens.Dispatcher` is a GenServer. `Dispatcher.push(topic, seq)` is a `GenServer.cast`.
  It raises `ArgumentError` in the caller if `seq` is not a positive integer. The `:name`
  option of `start_link/1` accepts only `MqttLens.Dispatcher`.
- `push/2` copies the topic with `:binary.copy/1` in the caller process, before the cast. This
  is the one rule for the topic in a batch: the caller can give any binary (for example the
  sub-binary from emqtt), and the cast message, the `Dispatcher` state and each broadcast batch
  hold only a copy of the topic bytes ([resource safety](/architecture/resource-safety.md),
  "Process limits"). `put/1` does not change: it returns `{:ok, seq}`.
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

## TopicTreeCache (as built, ml-y05.35.2.2, PR #142)

- `MqttLensWeb.TopicTreeCache` is one GenServer. It builds the topic tree of `TopicsLive` and
  keeps the results, so that pages with the same view share one build. It is the only source of
  the tree, for the static render and for the connected page.
- `fetch(scope, expanded, max_age_ms)` gives the visible nodes of the root and of the open
  nodes. The key of a result is the full term `scope.checked` (the only part of a scope that
  `Authz.visible?/2` uses, so it has the role filters and the view filter) and the set of open
  nodes. A result never goes to a page with a different access
  ([authorization](/features/authorization.md)).
- A kept result is used when no topic was added since its build (the same
  `Store.topics_version/0`). Then no build occurs. If a topic was added, a kept result of the
  same `Store` start is used only when its build started after the oldest time that the caller
  accepts (`max_age_ms` before the call). Otherwise the cache builds a new tree. A result of an
  earlier `Store` is never used.
- With no `Store` (`topics_version/0` is `nil`), the tree is empty.
- The call has no timeout: a process waits for one call at a time, and each build ends.
- The process sets `:message_queue_data` to `:off_heap`. The limits of the results are in
  [resource safety](/architecture/resource-safety.md), "Shared topic trees".
- An unknown call stops the cache with `:unexpected_call`. The `handle_cast` and
  `handle_info` catch-alls drop the message.

## Timeout and restart behavior

M6 depends on these three rules.

1. **`put/1` timeout.** The `Broker` catches the exit of `Store.put/1`. On `{:timeout, _}` it
   drops the message with reason `:store_timeout`. On `:noproc` (or another exit of the
   `Store`) it drops the message with reason `:store_down`. In both cases the `Broker` does not
   crash and does not reconnect. The exit term contains the call message with the topic and
   the payload (`{:timeout, {GenServer, :call, [pid, {:put, msg}, 1000]}}`). The `Broker` never
   logs it, never puts it into telemetry and never raises or exits with it again. Only the
   reason atom leaves the `catch`. A late reply does not stay in the `Broker` mailbox
   (`GenServer.call` uses a process alias, OTP 24 and later).
2. **`Store` restart.** The ETS tables belong to the `Store` process, so a crash deletes all
   data. The ingest supervisor is `rest_for_one`: a `Store` crash restarts the `Dispatcher` and
   the `Broker` too. The new `Broker` connects and subscribes again, so the retained messages
   fill the new store. The new `Dispatcher` broadcasts `:resync` (see "Dispatcher").
3. **Reads during a restart.** Reads never raise when a table is missing (see "Store"). `seq`
   stays unique over the restart, so a LiveView never mixes an old and a new entry with the
   same `seq`.

## Crash reports (T17)

A default GenServer crash report logs the last message, the state and the reason. For these
processes they can contain topics, payloads and the broker password. Thus:

- `Broker`, `Store`, `Dispatcher`, `Auth.Sessions` and `Auth.Flows` implement `format_status/1`
  (OTP 25 and later). The rules for the two auth processes are in the list below. It returns
  the status map with these changes:
  - `state`: only counters and sizes (for example the number of topics, entries, bytes, batch
    items, the connection state, the reconnect attempt). No topic, no payload, no password, no
    broker config.
  - `message`: the last message in a reduced form with no topic and no payload, for example
    `{:put, %{topic_bytes: 12, payload_bytes: 2048}}` or `{:publish, %{topic_bytes: 12,
    payload_bytes: 2048}}`. A message of an unknown shape becomes `:redacted`.
  - `reason` (`MqttLens.CrashReason` for `Broker`, `Store` and `Dispatcher`, ml-226): an atom
    stays. In a `{class, list}` reason the class stays if it is an atom, and an exception
    becomes its module; another class becomes `:redacted`. A list item stays only if it is
    `{module, function, arity, location}` with only `:file` (a charlist) and `:line` (an
    integer) in the location; an argument list becomes its arity. Each other item, and a list
    tail that is not a list, becomes `:redacted`. Another reason term becomes `:redacted`.
    `format_status/1` does not see the stack trace that OTP adds and cannot change it (see "As
    built (ml-mna.3, PR #71)" below).
  - `log` (the `:sys` debug log): `[]`.
  - `format_status/1` works for each state shape (also a state that is not the normal struct)
    and never raises.
- As built (ml-mna.3, PR #71): `format_status/1` cannot remove the arguments of a
  `function_clause` error. In OTP 28.5 `gen_server` `error_info/7` calls `format_status` with
  the reason only and then adds the raw stack trace to the report (`{Reason, StackTrace}`). The
  top frame of a `function_clause` error holds the call arguments, which can contain the topic
  and the payload. Thus `Store` has a catch-all
  `handle_call(_msg, _from, state)` that stops with the atom `:unexpected_call`. An unknown
  call gives no `function_clause` frame with arguments. `Store` has no `handle_call` clause
  that can raise `function_clause` for a call. The reason is an atom, so the report has no
  argument frame. `Broker` and `Dispatcher` must do the same for their calls. The stack trace in
  a report does not show arities: it shows the real arguments of the top frame, unless the log
  filter changes them.
- The global filter `MqttLens.LogFilter` (owner decision 2026-12-09, ml-mna.3.6; ml-mna.6,
  PR #102) covers errors that `format_status/1` cannot change. It is one primary filter for the
  crash reports of all processes (`{:gen_server, :terminate}`, `{:gen_statem, :terminate}`,
  `{:proc_lib, :crash}`). In each stack frame it puts the arity in place of the arguments. It
  keeps the reason only if it is an atom; an exception becomes its module name; any other reason
  becomes `:redacted`. It also
  reduces the process label of a terminate report and replaces the supervisor errors about an
  unexpected message (ml-rre; [observability](/architecture/observability.md)). It is added with `:logger.add_primary_filter/2`, so it runs before
  `:logger_translator`. It also covers the crash lines of a `Task`, of a plain process and of an
  HTTP request (ml-e68, PR #146; the rules are in
  [observability](/architecture/observability.md)).
- The client functions of `Auth.Sessions` and `Auth.Flows` call through
  `MqttLens.Auth.SafeCall` (ml-afc.5.7). A failed call still exits the caller, but the exit
  reason is one atom of a closed list, with no argument of the call, also with no `LogFilter`:
  `:auth_flows_timeout`, `:auth_flows_noproc`, `:auth_flows_down`, `:auth_sessions_timeout`,
  `:auth_sessions_noproc` or `:auth_sessions_down`. A stop reason of the server is `down`. The
  reason is an atom because `MqttLens.LogFilter` keeps only an atom reason in a crash line.
- `Auth.Sessions` and `Auth.Flows` follow the same rules (review finding on PR #88, ml-afc.5.1;
  freeze rule reason 3). A raw session token, an `id_token`, a `live_socket_id`, a flow
  `state`, a `nonce` or a PKCE verifier is a usable credential. It must not be in the
  `format_status/1` output or in a crash report (the flow secrets are in the `put/1` call
  message, see below):
  - The client functions of `Auth.Sessions` (`create`, `lookup`, `touch`, `delete`) hash the
    session token with SHA-256 in the caller process, before the `GenServer.call`. The call
    message holds only the hash. `create/1` makes the token in the caller process, and it
    wraps the `id_token` in a 0-arity function that returns it (the form that the broker
    password has, see below), so `inspect/1` and `~p` of the call message do not show it. The
    owner process unwraps it only when it writes the ETS row. The live_socket_id is made from
    the hash in the owner process and is not in a call message.
  - `Auth.Flows.put/1` makes the flow ID, `state`, `nonce` and the PKCE verifier in the caller
    process. It sends `{:put, hash(flow_id), flow}` with the raw `state`, `nonce` and PKCE
    verifier in the call message (a frozen test requires them there; they are not in a 0-arity
    function). `format_status/1` reduces this message to `{:put, :redacted}`, so the crash
    report of `Flows` has none of them. `take/1` sends only a hash of the flow ID, never the raw flow ID.
    `MqttLens.LogFilter` puts the arity in place of the stack-frame arguments of a crash
    inside `handle_call`.
  - `Auth.Sessions` and `Auth.Flows` implement `format_status/1`. The `state` has only counts
    (sessions or flows in the table, limits, sweeper interval). The `message` is reduced to the
    call name and sizes, for example `{:create, :redacted}`; a message of an unknown
    shape is `:redacted`. The `reason` follows the rule for `Store`. The `log` is `[]`. It
    never raises. It never shows a token, a token hash, an `id_token`, a `live_socket_id`, a
    `state`, a `nonce`, a verifier or a flow ID.
  - Each has a catch-all `handle_call(_msg, _from, state)` that replies
    `{:error, :unexpected_call}` (fail closed) and keeps running. It has a catch-all
    `handle_cast/2` and `handle_info/2` that drop the message and keep running. None of them
    logs the message or the state. An unknown call does not make a `function_clause` report
    with the call arguments. The process keeps the sweeper message as a clause before the
    catch-all `handle_info`.
  - This differs from `Store` on purpose. A stop of `Store` loses only cached topics, so
    `Store` stops on an unknown call. A stop of `Auth.Sessions` loses all sessions (every user
    is logged out), and a stop of `Auth.Flows` loses all running logins. Thus these two
    processes must survive an unknown call, cast or info.
  - A failed broadcast does not stop `Auth.Sessions` ([sessions](/features/sessions.md),
    "Socket lifetime (T12)"). Its log event has none of the values above.
  - The stack-frame arguments of a crash inside a call clause are reduced by the global
    `MqttLens.LogFilter` (ml-mna.6, merged in PR #102; same rule as for `Store`). A test must
    make a call clause raise and check that the crash report has no token, `id_token`,
    `live_socket_id`, `state`, `nonce` or verifier text for the paths that the code controls.
- Elixir `Logger` keeps `handle_sasl_reports: false` (the default) in all envs. Thus the
  supervisor reports (with the child start arguments, which contain the broker config) and the
  `proc_lib` crash reports (with the mailbox) are not logged.
- The password in the broker config is in a form that neither `inspect/1` nor the Erlang `~p`
  format shows (for example a 0-arity function that returns it; emqtt accepts a function for
  `password`).
- The emqtt client process is not ours. Its log events and crash reports go through the log
  filter in [observability](/architecture/observability.md).

- As built (ml-y05.35.2.2): `TopicTreeCache` implements `format_status/1` too. The `state` has
  only the number of results and their bytes. The `message` and the `reason` are `:redacted`,
  and the `log` is `[]`. Thus no topic name and no filter is in a status or a crash report.

## Metrics tables and broker state (as built, PR #144 and #145)

These parts add no child to the application supervisor:

- `MqttLensWeb.Telemetry` owns the ETS tables of `MqttLensWeb.Telemetry.Exporter` (counters)
  and `MqttLensWeb.Telemetry.DropLog` (the `store_limit` log) and attaches their telemetry
  handlers in its `init/1`. The handlers run in the process that sends the event, so a crash of
  this supervisor or of a child does not stop the ingest
  ([observability](/architecture/observability.md), "Prometheus metrics").
- The `Broker` with the name `MqttLens.Broker` owns a `:protected` ETS table with its state:
  `:connected` (the broker accepted one root or more), `:refused` (the broker refused all roots
  at the last subscribe) or `:not_connected` (all other states). `Broker.status/0` reads the
  table and never waits for the process. With no table it gives `:not_connected`.
  A second row of the table (PR #155) says if the broker refused a part of the roots.
  `Broker.partly_refused?/0` reads it, with no wait. With no table it gives `false`. One insert
  writes both rows ([broker ingest](/features/broker-ingest.md)).
  `Broker.subscribe_status/0` subscribes the caller to the `{:broker_status, status}` messages
  on `MqttLens.PubSub`. Only a change sends a message. A failed broadcast does not stop the
  `Broker`.

## Send connection (as built, ml-orl.5, PR #198)

Only `MqttLens.Publish` sends through this connection, and no page calls `MqttLens.Publish` yet.
A release does not start with `publish.enabled = true`, so no release has these processes
([publish](/features/publish.md), "Send connection (as built)").

- `MqttLens.PublisherSupervisor` is a plain `Supervisor` child spec in `MqttLens.Application`,
  with no module of its own and with the restart type `:temporary`. Its one child is
  `MqttLens.Publisher`, restarted by the default limit of `Supervisor`. Failures of the
  connection to the broker do not end the process: it reconnects itself.
- When the process ends too often, its supervisor stops, and `MqttLens.Supervisor` does not
  start it again. The app continues. Sends are refused with `not_connected` until a restart of
  the app.
- The `Publisher` owns a `:protected` ETS table with `:connected` or `:not_connected`.
  `Publisher.status/0` reads it and never waits.
- Each send runs the client call in a short helper process. A guard process for each client
  kills the client when the `Publisher` ends.
- The `Publisher` implements `format_status/1`: the state shows only the connection and the
  attempt, the message is `:redacted`, the reason goes through `MqttLens.CrashReason` and the
  log is `[]`.

## Sending supervisor (as built, ml-orl.7, PR #200)

Only with `publish.enabled = true`, so no release has these processes. No page calls
`MqttLens.Publish` yet ([publish](/features/publish.md), "Send function and checks (as built)").

- `MqttLens.SendingSupervisor` is a `Supervisor` child spec in `MqttLens.Application`, with no
  module of its own, `one_for_one`, with the restart type `:temporary` and the default restart
  limit of `Supervisor`. Its children are `MqttLens.Publish.Limits` and `MqttLens.Audit`.
- It starts before the supervisor of the send connection and before the endpoints, also when
  `:start_publisher` is `false`.
- When its children end too often, it stops, and `MqttLens.Supervisor` does not start it again.
  The app continues. Then each send is refused until a restart of the app: check 1 gets no answer
  from the limits (`check_failed`), and the audit writer cannot write the line of the refusal, so
  the app logs `publish_audit_failed`.
- `Application.start_audit/0` reads `secret_key_base` from the app env when the child starts.
  Thus the key is not in the child specification, which supervisor reports print.

## Start order

The application supervisor (one_for_one, name `MqttLens.Supervisor`) starts its children in
this order (owner decision 2026-12-11, ml-afc.5; as built in ml-mna.6, PR #102):
`MqttLensWeb.Telemetry`, `Phoenix.PubSub`, `Auth.Sessions`, `Auth.Flows`, the
`MqttLensWeb.LiveLimits.Registry` (ml-dek.6), `MqttLensWeb.TopicTreeCache` (ml-y05.35.2.2,
before the endpoints), the `Auth.Oidc` children, `MqttLens.RateLimit`
(ml-afc.11), the ingest supervisor `MqttLens.IngestSupervisor`, `MqttLens.SendingSupervisor`
(only with `publish.enabled = true`; ml-orl.7), the supervisor of the send
connection (only with `publish.enabled = true`; ml-orl.5), then the endpoints
(`MqttLensWeb.Endpoint`, `MqttLensWeb.OpsEndpoint`). `Auth.Oidc` is a child only when the
`:oidc` app env is set (production; tests start it with `start_supervised`). This is the
dependency order:

- `Phoenix.PubSub` starts before `Auth.Sessions`, because `Auth.Sessions` broadcasts on it.
  At shutdown the children stop in reverse order, so `Phoenix.PubSub` stops after
  `Auth.Sessions`.
- `Phoenix.PubSub` starts before the ingest supervisor, because the `Dispatcher` broadcasts on
  it.
- The endpoints start last, so no request comes before the stores run.

The order does not close the gap of a `Phoenix.PubSub` restart: the supervisor is
`one_for_one`, so `Auth.Sessions` keeps running while `Phoenix.PubSub` restarts. Thus a failed
broadcast must not stop `Auth.Sessions` ([sessions](/features/sessions.md), "Socket lifetime
(T12)", rule for a failed broadcast).

The ingest supervisor is a plain `Supervisor` child spec in `MqttLens.Application`. Its id and
name are `MqttLens.IngestSupervisor`. It has no module of its own. Its strategy is
`:rest_for_one`. Its children, in this order: `Store`, then `Dispatcher`, then `Broker`. A crash
of the `Broker` restarts only the `Broker`. A crash of the `Dispatcher` restarts the
`Dispatcher` and the `Broker`. A crash of the `Store` restarts all three.

Restart intensity (closes ml-mna.1.12): the ingest supervisor has no `max_restarts` or
`max_seconds` option. It uses the OTP default, 3 restarts in 5 s. If the children exceed this
rate, `MqttLens.IngestSupervisor` stops, and `MqttLens.Supervisor` (also with the OTP default)
restarts it. A repeated failure can stop the application. The `Broker` does not crash on a
connection error: it handles the exit of the emqtt client and reconnects with its own backoff
([broker ingest](/features/broker-ingest.md), "Broker connection"). Thus the restart rate stays
low in normal operation.

`Broker`, `Store`, `Dispatcher` and `TopicTreeCache` set `:message_queue_data` to `:off_heap`. The `Broker` child
is not started when the app env `:start_broker` is `false`. `config/test.exs` sets it to
`false`. Integration tests start the `Broker` with their own options.

# Concerns and open questions

1. **Start order of `Auth.Sessions` and `Phoenix.PubSub` (closed, owner decision 2026-12-11,
   ml-afc.5).** The earlier tree started `Auth.Sessions` and `Auth.Flows` before
   `Phoenix.PubSub`. A broadcast on a stopped PubSub raises `ArgumentError`
   (`Phoenix.PubSub.broadcast/3` calls `Registry.meta/2`). This can occur at shutdown and
   during a PubSub restart. An exception stops `Auth.Sessions`, and all sessions are lost.
   The owner accepted both recommendations of the architect:
   - (a) The child order in "Start order" above: `Phoenix.PubSub` before `Auth.Sessions`.
   - (b) The rule for a failed broadcast in [sessions](/features/sessions.md), "Socket
     lifetime (T12)": `Auth.Sessions` deletes the ETS row first, then broadcasts. A failed
     broadcast does not stop `Auth.Sessions`. It logs one fixed event with no token, no token
     hash and no `live_socket_id`. The LiveView check every 60 s then closes the sockets.

   Tests (owner-approved test change): the ml-afc.5 criterion 9 test checks
   `Phoenix.PubSub` < `Auth.Sessions` < `Auth.Flows` < `MqttLensWeb.Endpoint`. A new test
   stops the PubSub, calls `delete/1`, and checks that it returns `:ok`, that the session is
   gone, and that `Auth.Sessions` stays alive.

# Citations

1. [Resource safety](/architecture/resource-safety.md)
2. [Broker ingest](/features/broker-ingest.md)
3. [Authorization](/features/authorization.md)
