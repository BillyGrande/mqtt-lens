---
type: feature
title: Authorization
description: Role model, server-side checks and the LiveView event rule.
status: approved
tags: [authz, security]
generated:
  by: claude-sonnet-5-5
  at: 2026-12-07T17:31:50Z
verified:
  - by: human:BillyGrande
    at: 2026-11-28T00:00:00Z
x-mqttlens-source: docs/DESIGN.md §5
x-mqttlens-beads: [ml-1qx.1, ml-1qx.2, ml-1qx.2.1, ml-1qx.2.1.1, ml-1qx.2.1.3, ml-1qx.2.1.5, ml-1qx.2.1.6, ml-1qx.2.1.7]
---

# Authorization

## Model

Configured in `runtime.exs` from a mounted TOML or JSON config file (no atoms from config values):

```toml
[[roles]]
name   = "dev-read"
groups = ["/mqtt-lens/dev"]             # Keycloak group paths, exact match
allow  = ["telemetry/dev/#", "events/dev/#"]
deny   = ["events/dev/secrets/#"]

[[roles]]
name   = "ops-read-all"
groups = ["/mqtt-lens/ops"]
allow  = ["#"]
deny   = []
```

- Deny by default. A topic is visible if at least one role allows it **and** no role of
  the user denies it.
- Filters use MQTT wildcard rules (`+` = one level, `#` = rest, at the end only).
- `$`-topics (for example `$SYS/...`) never match a first-level `+` or `#`. This follows the
  MQTT specification. They are visible only with an explicit `$SYS/#` allow.
- Filters are checked at startup: an invalid filter stops the application (fail closed).
- At login, the user's roles compile into one `%MqttLens.Authz.Scope{}` struct. The struct
  is kept in the session and assigned to the socket.

## Topic matcher (as built)

Module `MqttLens.Authz.Topic` (`lib/mqtt_lens/authz/topic.ex`) is pure. It has no state and makes no atoms from input.

- `validate_topic/1` and `validate_filter/1` return `:ok` or `{:error, reason}`. They never raise. Non-binary input gives `{:error, :not_a_binary}`.
- A topic name or a filter has 1 to 65 535 bytes, is valid UTF-8, and has no U+0000. A topic name has no `+` and no `#`.
- In a filter, `+` must be a whole level. `#` must be a whole level and the last level. Empty levels are allowed (`a//b`).
- `reason` is one of 8 fixed atoms: `:not_a_binary`, `:empty`, `:too_long`, `:invalid_utf8`, `:null_char`, `:wildcard_in_topic`, `:misplaced_plus`, `:misplaced_hash`.
- `matches?(filter, topic)` returns a boolean. The filter comes first. Use it only for values that passed validation. It raises `FunctionClauseError` on non-binary input.
  - `+` matches exactly one level, also an empty level.
  - `#` matches the rest of the topic and also the parent level (`a/#` matches `a`).
  - Matching is byte-exact and case-sensitive.
  - A topic whose first level starts with `$` does not match a filter whose first level is `+` or `#`. `$SYS/#` matches `$SYS/x`.
- `matches?/2` does not validate. An invalid filter can match nothing, so the caller must validate every filter and topic first. `Role.new/1`, `compile/2`, `narrow/2` and `visible?/2` do this (see "Model and Scope (as built)"). This is important for deny filters (fail closed).
- Tests: unit tests for each reason and the MQTT 5.0 examples (4.7.1.2, 4.7.1.3, 4.7.2), and 12 property tests with 1 000 runs each against a reference matcher in `test/support`. Coverage of the module is 100%. The reference matcher has the same clause structure as `Topic`, so the spec examples are the independent check (ml-1qx.1.2).

## Model and Scope (as built)

PR #37 (ml-1qx.2). The modules are pure. They have no state and make no atoms from input. Reading roles from the config file is not part of this step (M3.3).

- `MqttLens.Authz.Role` (`lib/mqtt_lens/authz/role.ex`): struct with `name` (string), `groups` (list of strings), `allow` and `deny` (lists of filters).
  - `Role.new/1` returns `{:ok, role}` or `{:error, reason}`. It never raises.
  - The input is a map with string keys only. The keys must be exactly `name`, `groups`, `allow` and `deny`. A missing or unknown key gives `{:error, :bad_keys}`. Atom keys also give `:bad_keys`.
  - `reason` is `:not_a_map`, `:bad_keys`, `:bad_name`, `:bad_groups`, `:bad_allow`, `:bad_deny` or `{:bad_filter, :allow | :deny, topic_reason}`. A value that is not a string, or a list with a non-string item, gives the `:bad_*` reason.
  - `Role.check/1` is the one validation of a role: name, groups, allow, deny, and every filter through `Topic.validate_filter/1`. An invalid deny filter matches nothing, so it would fail open. `Role.new/1` uses `Role.check/1` and rejects it. `compile/2` and `roles_for_groups/2` also use it (ml-1qx.2.1, ml-1qx.2.1.1). `visible?/2` uses `Role.valid_filters?/1`, the same filter check. This is needed because the `Role` struct is public: a role made with a struct literal or `struct/2` skips `Role.new/1`.
- `MqttLens.Authz.Scope` (`lib/mqtt_lens/authz/scope.ex`): struct with `roles` (names), `allow`, `deny` and `view` (lists of filters). All default to `[]`, so the default scope sees nothing. The struct holds no function. `inspect/1` shows only `roles` (`@derive {Inspect, only: [:roles]}`), so no filter goes into a log. Build a scope only with `compile/2` and `narrow/2`.
- `MqttLens.Authz.compile(roles, user_groups)` returns a scope. A role applies when one of its groups equals one of the user's groups (exact string match). `allow` and `deny` are the joins of the filters of all applied roles. With no applied role, the scope sees nothing. Every role in the list is checked with `Role.check/1`, also a role that does not apply. If any role is invalid, or `roles` is not a proper list, the scope is empty (fail closed). It makes no atoms from input. Some input shapes still raise and so fail closed: `user_groups` that is not a list, and a bare `%{__struct__: Role}` map in `roles`. The open task ml-1qx.2.1.3 tracks them.
- `MqttLens.Authz.roles_for_groups(roles, user_groups)` returns the names of the applied roles (for M4). It shares the private `checked_applied/2` with `compile/2`, so the two agree on every input. If any role is invalid, it returns `[]`, so the M4 gate "no role, no session" fails closed.
- `MqttLens.Authz.visible?(scope, topic)` returns a boolean. It is `false` when the topic fails `Topic.validate_topic/1` (also for non-binary input). Otherwise it is `true` only when some allow filter matches, no deny filter matches and every view filter matches. Deny wins over allow. It checks `allow`, `deny` and `view` on every call, so a bad filter or a bad field in a hand-built `%Scope{}` gives `false` for every topic. The `$`-topic rule comes from `Topic.matches?/2`.
- `MqttLens.Authz.narrow(scope, filter)` validates the filter with `Topic.validate_filter/1`. It returns `{:ok, scope}` with the filter added at the end of `view`, or `{:error, topic_reason}` and the scope is not changed. A view filter can only hide more topics, so `narrow/2` never makes `visible?/2` true for a topic that was false before.
- Validation closes the fail-open risk of an invalid deny filter: every role is checked in `Role.new/1`, `compile/2` and `roles_for_groups/2`, every filter in `narrow/2`, and the scope and the topic in `visible?/2`. A hand-built `Role` or `Scope` also fails closed. Known limit: the check in `visible?/2` costs time on each call (ml-1qx.2.1.2, open; this text describes only the merged code).
- Tests: unit tests (`test/mqtt_lens/authz_test.exs`) and property tests (`test/mqtt_lens/authz/scope_property_test.exs`): narrow never widens, deny wins over allow, a scope from no roles sees nothing, and the `$`-topic rule. Further tests use struct-literal `Role` values and hand-built `Scope` values (invalid filters, atom name, improper lists), and properties for `roles_for_groups/2` (agrees with `compile/2`, names are strings). Coverage is 100% for `Authz`, `Authz.Scope`, `Authz.Role` and `Authz.Topic`; see [testing](/architecture/testing.md).

## Where the check runs

The check runs on the server, before any data goes into a render:

- Tree: a node is listed only if the user can see at least one topic under it.
  Counts include only the visible topics. (Otherwise the counts leak hidden topics.)
- Topic detail and history: "not found" if not allowed, the same as a topic that does not exist.
- Live updates: each message in a batch is checked against the scope and the view filter.
- The user's view filter can only narrow what the role allows. It never widens it.

`MqttLens.Authz.visible?(scope, topic)` is a pure function. It has property tests against a
simple reference implementation ([testing](/architecture/testing.md)).

## LiveView event rule (T4)

LiveView events are client input. The router does not protect them.

- Every `handle_event/3` and `handle_params/3` that takes a topic or a filter calls
  `Authz.visible?/2` (or `Authz.narrow/2` for a filter) **before** it reads the store.
- Event parameters are validated: only expected keys, strings only, max 1 024 bytes.
  An unknown event or a bad parameter is logged (`authz_denied`) and ignored.
- The MVP has only read events: `select_topic`, `expand_node`, `set_filter`, `pause`,
  `resume`, `set_view`. No event changes broker state.
- Tests send each event with a forbidden topic and check that no data is in the render.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Testing](/architecture/testing.md)
