---
type: architecture
title: Logging, audit and metrics
description: Log events, filtered parameters and Prometheus metrics.
status: draft
tags: [logging, metrics, audit]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-23T15:13:00Z
x-mqttlens-source: docs/DESIGN.md §9
x-mqttlens-beads: [ml-mna.1, ml-mna.7, ml-mna.7.11, ml-mna.8, ml-mna.2, ml-afc.5.1, ml-mna.6, ml-mna.3.6, ml-afc.9, ml-afc.11, ml-dek.2, ml-dek.6, ml-rs6]
---

# Logging, audit and metrics

- JSON logs to stdout (`logger_json`), with request IDs.
- Events: `login_success` (sub, email, roles), `login_denied` (sub, groups, reason),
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
- `filter_parameters`: `code`, `state`, `token`, `id_token`, `password`, `secret`, `_csrf_token`.
- Never logged: tokens, codes, cookies, session tokens, payloads, secrets. Topic names from
  the broker are not logged either ([broker ingest](/features/broker-ingest.md)).
- `broker_disconnected` logs only a reduced reason: a fixed atom and, if the broker sent one,
  the MQTT reason code ([broker ingest](/features/broker-ingest.md), "Broker connection").
- Prometheus metrics on :9090: messages received/dropped, topics, store bytes, LiveView sockets,
  logins by result, rate-limit hits, broker connection state, atom count, process count,
  VM memory. The ingest `:telemetry` event names are in
  [resource safety](/architecture/resource-safety.md), "Telemetry events".
- Ingest metrics as built (ml-mna.6, PR #102, `MqttLensWeb.Telemetry`):
  `mqtt_lens.ingest.stored.count` and `.bytes` (sum), `mqtt_lens.ingest.dropped.count` (sum,
  tag `reason`), `mqtt_lens.store.evicted.entries` and `.bytes` (sum, tag `kind`),
  `mqtt_lens.dispatcher.resync.count` (sum), `mqtt_lens.broker.connection.count` (sum, tag
  `state`) and `vm.system_counts.atom_count` (last value). A tag value is a fixed atom, never a
  topic or a payload.

## M4 and M6 events (as built)

- `logout` (sub): one time for each logout with a valid session.
- `authz_denied` (sub, event, reason): a rejected LiveView event
  ([authorization](/features/authorization.md)).
- `rate_limited` (ip): each refused `/auth/*` request. `rate_limited` (sub,
  `limit=live_events`): a LiveView that the event limit stops.
- Not built: the events `session_expired` and `process_killed` (a killed LiveView gives only
  the OTP error report), and the metrics "LiveView sockets", "logins by result" and
  "rate-limit hits". See "Concerns and open questions".

## Crash reports and library log events (T17)

- `Broker`, `Store` and `Dispatcher` implement `format_status/1`, so their crash reports have
  no topic, no payload and no password. `Auth.Sessions` and `Auth.Flows` implement it too, so
  their crash reports have no session token, `id_token`, `live_socket_id`, flow `state`,
  `nonce` or PKCE verifier ([supervision tree](/architecture/supervision-tree.md),
  "Crash reports"). The flow secrets are in the `Flows.put/1` call message, and
  `format_status/1` reduces it to `{:put, :redacted}` in the crash report of `Flows`. Residual
  risk: stack-frame arguments of a crash inside `handle_call` can still show them until
  `MqttLens.LogFilter` (ml-mna.6) merges, as for `Store`. `LogFilter` is merged (PR #102) and
  reduces them. A second residual risk is the caller
  exit reason of a failed `Flows.put/1` call (timeout, noproc, server exit): it holds the call
  message with the raw values, and the crash log of the caller shows them. ml-afc.5.7 closes
  it later (the client functions catch the exit and exit with a fixed reason).
  `MqttLens.LogFilter` reduces it. Their catch-all `handle_call`, `handle_cast` and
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
  - The location of a stack frame has an allow-list (ml-rs6, PR #127): a printable `:file`, an
    integer `:line` and `error_info` with only its `module` atom. All other keys are removed,
    also the `cause` of a failed binary construction, which holds the bad value. A frame of an
    unknown shape, also with a wrong type of module, function or fun, becomes `:redacted`. The
    crash report stays; only the unknown value is removed.
  - It redacts the event values of the emqtt client (a log event with an `mfa` module whose name
    starts with `emqtt`). The event keeps its `msg` text. The values of `data`, `reason`,
    `stacktrace` and all other keys become `:redacted`. This covers `frame_parse_error` with
    packet bytes (the emqtt client has no `format_status`).
  - It leaves all other log events unchanged. The filter never raises: an event of an unknown
    shape stays unchanged, or the filter drops it when the rewrite fails. Its tests send events
    with a known topic, payload and password and check the output.

# Concerns and open questions

1. **Events and metrics that are not built.** The list above names `session_expired`,
   `process_killed` and the metrics "LiveView sockets", "logins by result" and "rate-limit
   hits". The code does not have them. Open: which task builds them, or does the list change?
2. **Log events outside the OTP crash reports (ml-e68).** `LogFilter` does not change the log
   events of a `Task`, of a plain spawn or of Bandit. A test during ml-rs6 showed the value of
   a failed binary construction in each of them. Bandit makes the exception text before it
   logs, so a change of the stack frame cannot remove the value. `lib/` has no `Task` or spawn
   now; a crash in an HTTP request uses the Bandit path.
3. **Start arguments in supervisor reports (ml-irg).** `LogFilter` changes only the reason of
   a supervisor report. The offender entry keeps `mfargs` with the start arguments. This is
   from the code only; it is not tested.
