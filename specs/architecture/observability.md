---
type: architecture
title: Logging, audit and metrics
description: Log events, filtered parameters and Prometheus metrics.
status: draft
tags: [logging, metrics, audit]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
x-mqttlens-source: docs/DESIGN.md §9
x-mqttlens-beads: [ml-mna.1, ml-mna.7, ml-mna.7.11, ml-mna.8, ml-mna.2, ml-afc.5.1, ml-mna.6, ml-mna.3.6, ml-afc.9, ml-afc.11, ml-dek.2, ml-dek.6, ml-rs6, ml-e68, ml-y05.35.3.2, ml-40j.12, ml-40j.16, ml-y05.35.1.5, ml-40j.17, ml-irg, ml-afc.5.7, ml-40j.19, ml-rre, ml-40j.20, ml-orl, ml-orl.1, ml-orl.2, ml-orl.4, ml-orl.15, ml-orl.3, ml-orl.16, ml-orl.6, ml-orl.5, ml-orl.17, ml-orl.7, ml-orl.18]
---

# Logging, audit and metrics

- JSON logs to stdout (`logger_json`), with request IDs. The app uses a request ID of a client
  only when it has only safe characters ([web security](/features/web-security.md), "Errors").
- Events: `login_success` (sub, email, roles, `session_ref`), `login_denied` (sub, groups, reason),
  `login_failed` (reason), `logout`, `session_expired`, `authz_denied` (sub, event, reason),
  `rate_limited` (ip or sub), `broker_connected`, `broker_disconnected`,
  `broker_subscribe_denied` (root; a config value, see [broker ingest](/features/broker-ingest.md)), `broker_anonymous`, `store_limit`,
  `process_killed` (max heap).
- `broker_anonymous`: level `:warning`, log metadata `event: :broker_anonymous`. The text starts
  with `INSECURE:`. The app logs it one time for each application start, only if `[broker]
  anonymous = true`. The text and the log metadata contain no secret, no host name, no
  username, no `client_id` and no topic. The text is fixed: it contains no config value. The
  only metadata key that the app adds is `event`. Thus the log entry has only the level, the
  `event` metadata and the fixed text (and the metadata that the logger adds to each entry,
  for example the time). The source is
  `MqttLens.Config.Broker.log_startup_warning/1` (built in ml-mna.2; `application.ex` calls it before the ingest supervisor starts since ml-mna.6; the console format does not print the `event` key yet, ml-mna.2.2). See [broker ingest](/features/broker-ingest.md),
  "Anonymous broker access (opt-in)", and [decision 0014](/decisions/0014-anonymous-broker-opt-in.md).
- `filter_parameters`: `code`, `state`, `token`, `id_token`, `password`, `secret`, `_csrf_token`,
  `nonce`, `access_token`, `refresh_token`, `client_secret` and `payload` (ml-orl.4).
- Never logged: tokens, codes, cookies, session tokens, payloads, secrets. Topic names from
  the broker are not logged either ([broker ingest](/features/broker-ingest.md)).
- `broker_disconnected` logs only a reduced reason: a fixed atom and, if the broker sent one,
  the MQTT reason code ([broker ingest](/features/broker-ingest.md), "Broker connection").
- Prometheus metrics on :9090 (see "Prometheus metrics"). Planned but not built: logins by
  result and rate-limit hits. The ingest `:telemetry` event names are in
  [resource safety](/architecture/resource-safety.md), "Telemetry events".
- Ingest metrics as built (ml-mna.6, PR #102, `MqttLensWeb.Telemetry`):
  `mqtt_lens.ingest.stored.count` and `.bytes` (sum), `mqtt_lens.ingest.dropped.count` (sum,
  tag `reason`), `mqtt_lens.store.evicted.entries` and `.bytes` (sum, tag `kind`),
  `mqtt_lens.dispatcher.resync.count` (sum), `mqtt_lens.broker.connection.count` (sum, tag
  `state`) and `vm.system_counts.atom_count` (last value). A tag value is a fixed atom, never a
  topic or a payload.

## Prometheus metrics (as built, ml-y05.35.3.2, PR #145)

`GET /metrics` on the ops endpoint (port 9090) gives the Prometheus text format 0.0.4. The
app has its own exporter, `MqttLensWeb.Telemetry.Exporter`, with no new dependency. Each name
has the prefix `mqtt_lens_`.

| Metric | Type | Value |
|---|---|---|
| `ingest_stored_messages_total`, `ingest_stored_bytes_total` | counter | Stored messages and their bytes. |
| `ingest_dropped_messages_total` | counter, label `reason` | `queue_full`, `topic_too_long`, `topic_invalid`, `max_topics`, `store_timeout`, `store_down`, `other`. |
| `store_evicted_entries_total`, `store_evicted_bytes_total` | counter, label `kind` | `history`, `payload`, `other`. |
| `dispatcher_resyncs_total` | counter | Resyncs. |
| `broker_connected` | gauge | 1 while the connection is up and the broker process is alive, else 0. |
| `store_topics`, `store_topics_limit` | gauge | Topics and `max_topics`. |
| `store_entries`, `store_entries_limit` | gauge | Entries and `max_topics` times `history_per_topic`. |
| `store_bytes`, `store_bytes_limit` | gauge | Bytes and `byte_budget`. |
| `live_sockets` | gauge | LiveView sockets that hold a slot. |
| `vm_atoms`, `vm_processes`, `vm_memory_bytes` | gauge | VM values. |

Rules:

- No metric has a topic, a payload, an address or another external value. A label value comes
  from a fixed list in the code. All series of a label are there from the start.
- The telemetry handlers run in the process that sends the event. They only add to counters in
  a public ETS table. No event sends a message. A handler lets no error out.
- The gauges are read at the scrape. A scrape does not call the `Store` or the `Broker` and
  does not read the tables with topics.
- `MqttLensWeb.Telemetry` owns the table. A restart of it sets the counters to 0.
- The metrics are not in the public route ([deployment](/architecture/deployment.md), P6).

The log event `store_limit` (`MqttLensWeb.Telemetry.DropLog`) has level `:warning`, the
`reason` and the number of drops since the last line of this reason. It has no topic and no
payload. For each reason there is at most one line per minute. The first drop gives a line at
once. The drops after the last line show with a later drop of the same reason.

## M4 and M6 events (as built)

- `logout` (sub): one time for each logout with a valid session.
- `authz_denied` (sub, event, reason): a rejected LiveView event
  ([authorization](/features/authorization.md)).
- `rate_limited` (ip): each refused `/auth/*` request. `rate_limited` (sub): a LiveView that
  the event limit stops. `rate_limited` (sub, `limit=live_events`): a LiveView that the limit
  of the waiting events stops ([resource safety](/architecture/resource-safety.md)).
- Not built: the events `session_expired` and `process_killed` (a killed LiveView gives only
  the OTP error report), and the metrics "logins by result" and "rate-limit hits". See
  "Concerns and open questions".

## Audit of sending (planned; parts are built)

The rules are in [publish](/features/publish.md), section 6. The app cannot send now. Built
(ml-orl.4, PR #193): the writer `MqttLens.Audit` for `publish_start`, `publish_result` and
`publish_audit_failed`, and the filter key `payload`. Built (ml-orl.3, PR #195): the startup
warning `publish_anonymous`. Built (ml-orl.5, PR #198): the log events `publish_connected` and
`publish_disconnected` of the send connection. Built (ml-orl.6, PR #197): `session_ref` and its
field in `login_success`. Built (ml-orl.7, PR #200): `MqttLens.Publish` calls the writer and the
send connection, and the application starts the writer only with `publish.enabled = true`.
**No page calls `MqttLens.Publish` yet.** A release does not start with
`publish.enabled = true` ([publish](/features/publish.md), P2.7), so it writes none of the
events with the name `publish_`. The metrics below are not built. The details of the writer are in
[publish](/features/publish.md), "Audit writer (as built)".

- `publish_start`: one audit line immediately before a send.
- `publish_result`: one audit line for each send and each refusal, with `sub`, `session_ref`,
  topic, size, QoS, retain, result, reason and time. P6.1 names the exceptions. The payload is
  never in the line. The line has a keyed hash over the `send_id` and the payload
  (`payload_mac`).
- `session_ref` (built, ml-orl.6): a random value for each session that gives no access, 16
  lower-case hexadecimal digits. The text of `login_success` ends with ` session_ref=<ref>`.
- The audit lines are JSON objects on standard output. They do not go through the `Logger`,
  because its overload protection can drop lines. If the app cannot write `publish_start`, it
  does not send.
- The topic of these lines is a topic that the user entered. The rule "topic names from the
  broker are not logged" does not change.
- `publish_anonymous` (built, ml-orl.3): level `:warning`, one time for each application start, only with
  `publish.enabled = true` and `publish.anonymous = true`. It has the rules of
  `broker_anonymous`: a fixed text that starts with `INSECURE:`, and no config value. The text
  says that the checks of the app are the only control for sent messages. With
  `broker.tls = false`, a second fixed text says that the connection is not encrypted.
- `publish_connected` (`:info`) and `publish_disconnected` (`:warning`), built (ml-orl.5): as
  `broker_connected` and `broker_disconnected`, for the send connection. The log metadata has
  `event` and, for `publish_disconnected`, `reason`, one atom of the fixed list of
  `MqttLens.Broker.Connection` (the text is `publish_disconnected reason=<atom>`). No topic,
  payload, user or password.
- `publish_audit_failed`: level `:error`, when the app cannot write an audit line. It has the
  `send_id` and the field `line`. `line` = `start` means that the app did not send. It has no
  topic, no `sub` and no payload. As built: log metadata `event: :publish_audit_failed` and the
  exact text `publish_audit_failed send_id=<32 hex digits> line=start` (or `line=result`). The
  value of `line` is only in the text, not in the metadata, because the `Logger` uses the key
  `line` for the source line.
- `filter_parameters` has the key `payload` (as built).
- Metrics: `publish_requests_total` (counter, label `result` with the values `sent`, `refused`
  and `unknown`) and `publish_connected` (gauge). No metric has a topic or a `sub`.

## Crash reports and library log events (T17)

- `Broker`, `Store` and `Dispatcher` implement `format_status/1`, so their crash reports have
  no topic, no payload and no password. `Auth.Sessions` and `Auth.Flows` implement it too, so
  their crash reports have no session token, `id_token`, `live_socket_id`, flow `state`,
  `nonce` or PKCE verifier ([supervision tree](/architecture/supervision-tree.md),
  "Crash reports"). The flow secrets are in the `Flows.put/1` call message, and
  `format_status/1` reduces it to `{:put, :redacted}` in the crash report of `Flows`.
  `MqttLens.LogFilter` also reduces the stack-frame arguments of a crash. When a call to
  `Auth.Flows` or `Auth.Sessions` fails, the exit reason of the caller is a fixed atom with no
  argument of the call (ml-afc.5.7). Their catch-all
  `handle_call`, `handle_cast` and
  `handle_info` do not log the message or the state, and the processes keep running.
- `handle_sasl_reports` stays `false`, so supervisor reports and `proc_lib` crash reports are
  not logged.
- `MqttLens.LogFilter` (ml-mna.6, PR #102; owner decision 2026-12-09, ml-mna.3.6). The
  application adds it as a primary logger filter in `MqttLens.Application.start/2`, before the
  ingest supervisor starts (`:logger.add_primary_filter/2`, one time; it runs before
  `:logger_translator`). It has this scope:
  - It rewrites the OTP crash reports of **all** processes (`{:gen_server, :terminate}`,
    `{:gen_statem, :terminate}`, `{:gen_event, :terminate}`, `{:proc_lib, :crash}` and the
    supervisor reports). In each stack frame the arity replaces the arguments. The reason stays
    only if it is an atom; an exception becomes its module name; any other reason becomes
    `:redacted`. The last message, the state, the queue and the process dictionary are removed.
    The module names in the frames stay, so the crash stays visible.
  - A supervisor report keeps only known entries (ml-irg): the supervisor, the error context,
    the reason and the child (`offender` or `started`). In the child, the number of arguments
    replaces the start arguments (`:undefined` if it is not known), and the id stays only if it
    is an atom. The module, the function, the pid and the restart data stay. The name of the
    supervisor keeps only atoms and pids. An unknown value becomes `:redacted`, and an unknown
    key is removed. This also applies when `handle_sasl_reports` is `true`. A `name` in a
    terminate report stays only if it is an atom or a pid.
  - The location of a stack frame has an allow-list (ml-rs6, PR #127): a printable `:file`, an
    integer `:line` and `error_info` with only its `module` atom. All other keys are removed,
    also the `cause` of a failed binary construction, which holds the bad value. A frame of an
    unknown shape, also with a wrong type of module, function or fun, becomes `:redacted`. The
    crash report stays; only the unknown value is removed.
  - In a terminate report of a `GenServer`, a `gen_statem` or a `gen_event`, the process label
    stays only if it is an atom (also `:undefined`). Each other label becomes `:redacted`. A
    report with no label gets none. In a `proc_lib` crash report each label becomes `:redacted`
    (ml-rre, PR #179).
  - It replaces the error of a supervisor about a message that it does not expect (OTP
    supervisor, `DynamicSupervisor` and `Task.Supervisor`) with its own text (ml-rre). The text
    says that the supervisor received an unexpected message and has the pid from the event
    metadata, not a registered name. It has no part of the message or of the report.
  - It redacts the event values of the emqtt client (a log event with an `mfa` module whose name
    starts with `emqtt`). The event keeps its `msg` text. The values of `data`, `reason`,
    `stacktrace` and all other keys become `:redacted`. This covers `frame_parse_error` with
    packet bytes (the emqtt client has no `format_status`).
  - It replaces the crash lines of a `Task`, of a plain process and of an HTTP request
    (Bandit) with its own text (ml-e68, PR #146). The text and the `crash_reason` metadata have
    only the exception module (or an atom reason, else `:redacted`) and, for each stack frame,
    the module, function, arity, file and line. Only these metadata keys stay: `time`, `gl`,
    `pid`, `domain`, `mfa`, `file`, `line`, `request_id`, `stream_id`, and `crash_reason`. An
    unknown shape gives a line with `:redacted`; the filter does not drop the event.
  - It leaves all other log events unchanged. The filter never raises: an event of an unknown
    shape stays unchanged, or the filter drops it when the rewrite fails. Its tests send events
    with a known topic, payload and password and check the output.

# Concerns and open questions

1. **Events and metrics that are not built.** The list above names `session_expired`,
   `process_killed` and the metrics "logins by result" and "rate-limit hits". The code does not
   have them. Open: which task builds them, or does the list change?
