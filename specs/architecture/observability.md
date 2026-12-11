---
type: architecture
title: Logging, audit and metrics
description: Log events, filtered parameters and Prometheus metrics.
status: draft
tags: [logging, metrics, audit]
generated:
  by: claude-sonnet-5-5
  at: 2026-12-11T18:00:00Z
x-mqttlens-source: docs/DESIGN.md §9
x-mqttlens-beads: [ml-mna.1, ml-mna.7, ml-mna.7.11, ml-mna.8, ml-mna.2, ml-afc.5.1]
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
  `MqttLens.Config.Broker.log_startup_warning/1` (built in ml-mna.2; `application.ex` does not call it yet, ml-mna.6; the console format does not print the `event` key yet, ml-mna.2.2). See [broker ingest](/features/broker-ingest.md),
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

## Crash reports and library log events (T17)

- `Broker`, `Store` and `Dispatcher` implement `format_status/1`, so their crash reports have
  no topic, no payload and no password. `Auth.Sessions` and `Auth.Flows` implement it too, so
  their crash reports have no session token, `id_token`, `live_socket_id`, flow `state`,
  `nonce` or PKCE verifier ([supervision tree](/architecture/supervision-tree.md),
  "Crash reports"). The flow secrets are in the `Flows.put/1` call message, and
  `format_status/1` reduces it to `{:put, :redacted}` in the crash report of `Flows`. Residual
  risk: stack-frame arguments of a crash inside `handle_call` can still show them until
  `MqttLens.LogFilter` (ml-mna.6) merges, as for `Store`. A second residual risk is the caller
  exit reason of a failed `Flows.put/1` call (timeout, noproc, server exit): it holds the call
  message with the raw values, and the crash log of the caller shows them. ml-afc.5.7 closes
  it later (the client functions catch the exit and exit with a fixed reason).
  `MqttLens.LogFilter` reduces it. Their catch-all `handle_call`, `handle_cast` and `handle_info` do not log
  the message or the state, and the processes keep running.
- `handle_sasl_reports` stays `false`, so supervisor reports and `proc_lib` crash reports are
  not logged.
- The MQTT client (emqtt) logs some events with packet bytes (for example `frame_parse_error`
  with the key `data`, at level `error`). It has no `format_status`. Thus the application adds
  a primary logger filter `MqttLens.LogFilter` when it starts (before the ingest supervisor).
  For each log event with an `mfa` module whose name starts with `emqtt`, and for each OTP
  error report (`gen_statem` terminate, `proc_lib` crash) of a process whose callback module
  or initial call is such a module, the filter keeps only the level, the
  event name (`msg`, a fixed string from the library code) and the `mfa`. It removes all other
  keys (`data`, `reason`, `stacktrace`, `event`, the state, the last message). The filter
  never raises; on an error it drops the event.
- The filter never changes other log events. Its tests send events with a known topic, payload
  and password and check the output.
