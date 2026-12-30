---
type: feature
title: Authorization
description: Role model, server-side checks and the LiveView event rule.
status: approved
tags: [authz, security]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
verified:
  - by: human:BillyGrande
    at: 2026-11-28T00:00:00Z
x-mqttlens-source: docs/DESIGN.md §5
x-mqttlens-beads: [ml-1qx.1, ml-1qx.2, ml-1qx.2.1, ml-1qx.2.1.1, ml-1qx.2.1.2, ml-1qx.2.1.2.1, ml-1qx.2.1.3, ml-1qx.2.1.5, ml-1qx.2.1.6, ml-1qx.2.1.7, ml-6rc.1, ml-dek.2, ml-dek.3, ml-dek.4, ml-y05.35.2.2, ml-40j.11, ml-40j.14, ml-40j.17, ml-wwz, ml-40j.19, ml-gz8, ml-40j.20, ml-40j.22, ml-40j.21, ml-orl, ml-orl.1, ml-v7e.1, ml-v7e.2, ml-orl.2, ml-orl.4, ml-orl.15, ml-orl.3, ml-orl.16, ml-orl.6, ml-orl.5, ml-orl.17]
---

# Authorization

## Model

Configured in `runtime.exs` from a mounted TOML or JSON config file (no atoms from config values):

```toml
[[roles]]
name   = "dev-read"
groups = ["/mqtt-lens/dev"]             # example: Keycloak group path, exact match
allow  = ["telemetry/dev/#", "events/dev/#"]
deny   = ["events/dev/secrets/#"]

[[roles]]
name   = "ops-read-all"
groups = ["00000000-0000-0000-0000-000000000001"]   # example: Entra ID group object ID
allow  = ["#"]
deny   = []
```

- `groups` holds the values of the provider's group claim, in the format that the provider
  sends ([OIDC login](/features/oidc-login.md), "Group claim values"). Match is exact
  and case-sensitive. The app does not know the provider.

- Deny by default. A topic is visible if at least one role allows it **and** no role of
  the user denies it.
- Filters use MQTT wildcard rules (`+` = one level, `#` = rest, at the end only).
- `$`-topics (for example `$SYS/...`) never match a first-level `+` or `#`. This follows the
  MQTT specification. They are visible only with an explicit `$SYS/#` allow.
- Filters are checked at startup: an invalid filter stops the application (fail closed).
- At login, the user's roles compile into one `%MqttLens.Authz.Scope{}` struct. The struct
  is kept in the session and assigned to the socket.

## Role format and publish (publish-ready)

**Sending is planned. It is not in the app.** The role permission (ml-orl.2, PR #192) and the
`[publish]` table with its startup checks (ml-orl.3, PR #195) are built, and the permission is in
the session (ml-orl.6, PR #197), and `MqttLens.Publish` checks it (ml-orl.7), but no page calls `MqttLens.Publish`. A release does not start with `publish.enabled = true`. A role config file needs no
breaking change. The rules for sending are in
[publish](/features/publish.md) and [decision 0016](/decisions/0016-publish-opt-in.md).

Rules for the format, now and later:

1. `allow` and `deny` mean **read** (subscribe-side visibility). Their meaning never changes.
   No key is renamed.
2. As built (ml-orl.3): a role with `publish = []` starts. A `publish` list that is not empty
   stops the start with no `[publish]` table, or with a table that has no `enabled` key. The line
   has the name and the number of the role, `bad_keys` and no filter. It comes before the other
   checks of this role. Thus an operator cannot think that publish works. Without
   `publish.enabled = true`, the loaded roles have no `publish` list
   ([publish](/features/publish.md), "Opt-in and startup checks (as built)").
3. As built: `Role.new/1` accepts `publish` as an optional key, a list of topic filters with
   default `[]`. A role file without `publish` stays valid and keeps its meaning. This is the
   reason that the change does not break.
4. Every new key is optional and has a default that gives no new access. A file that was valid
   before gives the same access after the change.
5. A user can send to a topic only when a `publish` filter of an applied role matches the
   topic, no `deny` filter of the user matches it, and the deployment permits the topic.
   `publish` gives no read access. `allow` gives no permission to send. As built: the role part
   (`PublishScope`). Planned: the deployment list and the send function.
6. As built: publish uses its own compiled permission, `PublishScope`, not the read `Scope`. A
   publish filter can never make `visible?/2` true.

The example of a role, the filter rules and the checks of each send are in
[publish](/features/publish.md), sections 1 and 4.

## Topic matcher (as built)

Module `MqttLens.Authz.Topic` (`lib/mqtt_lens/authz/topic.ex`) is pure. It has no state and makes no atoms from input.

- `validate_topic/1` and `validate_filter/1` return `:ok` or `{:error, reason}`. They never raise. Non-binary input gives `{:error, :not_a_binary}`.
- A topic name or a filter has 1 to 65 535 bytes, is valid UTF-8, and has no U+0000. A topic name has no `+` and no `#`.
- In a filter, `+` must be a whole level. `#` must be a whole level and the last level. Empty levels are allowed (`a//b`).
- `reason` is one of 8 fixed atoms: `:not_a_binary`, `:empty`, `:too_long`, `:invalid_utf8`, `:null_char`, `:wildcard_in_topic`, `:misplaced_plus`, `:misplaced_hash`.
- `validate_publish_filter/1` (as built, ml-orl.2) is for `publish` filters only. It applies
  `validate_filter/1` and then the rules of [publish](/features/publish.md), P1.2: no `#`
  (`:hash_wildcard`), no `+` as the first level (`:leading_plus`) and no `$` at the start of the
  first level (`:leading_dollar`). `validate_filter/1` did not change, so `allow` and `deny`
  still accept `#`, `+/a` and `$SYS/#`.
- `matches?(filter, topic)` returns a boolean. The filter comes first. Use it only for values that passed validation. It raises `FunctionClauseError` on non-binary input.
  - `+` matches exactly one level, also an empty level.
  - `#` matches the rest of the topic and also the parent level (`a/#` matches `a`).
  - Matching is byte-exact and case-sensitive.
  - A topic whose first level starts with `$` does not match a filter whose first level is `+` or `#`. `$SYS/#` matches `$SYS/x`.
- `matches?/2` does not validate. An invalid filter can match nothing, so the caller must validate every filter and topic first. `Role.new/1`, `compile/2` and `narrow/2` do this, and `visible?/2` validates the topic (see "Model and Scope (as built)"). This is important for deny filters (fail closed).
- `split/1` splits a binary at `/` and returns the list of levels. It makes no check. `matches_levels?(filter_levels, topic_levels)` is `matches?/2` for levels that are split already. It has the same rules, also the `$` rule. It does no check and no split. A topic level list is never empty (`split/1` of a binary gives at least one level), and `matches_levels?/2` has no clause for an empty list. `compile/2` and `narrow/2` call `split/1` one time per filter, so `visible?/2` does not split or check a filter on each call.
- Tests: unit tests for each reason and the MQTT 5.0 examples (4.7.1.2, 4.7.1.3, 4.7.2), and 12 property tests with 1 000 runs each against a reference matcher in `test/support`. Coverage of the module is 100%. The reference matcher has the same clause structure as `Topic`, so the spec examples are the independent check (ml-1qx.1.2).

## Model and Scope (as built)

PR #37 (ml-1qx.2). The modules are pure. They have no state and make no atoms from input. Reading roles from the config file is not part of this step (M3.3).

- `MqttLens.Authz.Role` (`lib/mqtt_lens/authz/role.ex`): struct with `name` (string), `groups` (list of strings), `allow`, `deny` and `publish` (lists of filters).
  - `Role.new/1` returns `{:ok, role}` or `{:error, reason}`. It never raises.
  - The input is a map with string keys only. The keys must be `name`, `groups`, `allow`, `deny` and, optionally, `publish` (default `[]`, ml-orl.2). A missing or unknown key gives `{:error, :bad_keys}`. Atom keys also give `:bad_keys`.
  - `reason` is `:not_a_map`, `:bad_keys`, `:bad_name`, `:bad_groups`, `:bad_allow`, `:bad_deny`, `{:bad_name | :bad_groups, fault}`, `{:bad_filter, :allow | :deny, topic_reason}`, `:bad_publish`, `{:bad_filter, :publish, publish_reason}` or `{:too_many_filters, :publish}` (more than 32). A `publish` value of `nil` or `false` is `:bad_publish`, not the default. A value that is not a string, or a list with a non-string item, gives the `:bad_*` reason.
  - Names and groups (ml-wwz): a name and each group has at most 256 bytes, is valid UTF-8, is not empty or only white space, and has no control character (C0, DEL, C1) and no code point of the invisible set (Default_Ignorable_Code_Point). Together this is the escape set of the display for topic names ([web security](/features/web-security.md), "Escape rule and cut rule"), so it also has the variation selectors (for example U+FE0F in emoji) (ml-gz8, PR #182). `role.ex` has its own copy of the list, and a test compares the two sets over all code points (`test/mqtt_lens/authz/role_invisible_names_test.exs`). `fault` is `:too_long`, `:invalid_utf8`, `:blank`, `:control_character` or `:invisible_character`. It has no part of the input. The configuration does not start with such a role, and the error names the role and the reason. A group path that starts with `/`, spaces inside a name and letters that are not ASCII are accepted.
  - `Role.applied(roles, user_groups)` (as built, ml-orl.2) returns the roles that apply, in the order of the list. It returns no role when a role in the list is invalid, or when `user_groups` is not a proper list of strings. `compile/2`, `roles_for_groups/2` and `PublishScope.compile/2` use it. It returns roles only, never a compiled permission.
  - `inspect/1` of a `Role` shows only `name` and `groups`, so a log or an error text has no filter.
  - `Role.check/1` is the one validation of a role: name, groups, allow, deny, publish, every read filter through `Topic.validate_filter/1` and every `publish` filter through `Topic.validate_publish_filter/1`. Thus a bad `publish` list in one role also makes each read scope empty. An invalid deny filter matches nothing, so it would fail open. `Role.new/1` uses `Role.check/1` and rejects it. `compile/2` and `roles_for_groups/2` also use it, through `Role.applied/2` (ml-1qx.2.1, ml-1qx.2.1.1). `Role.valid_filters?/1` does not exist any more. This check is needed because the `Role` struct is public: a role made with a struct literal or `struct/2` skips `Role.new/1`.
- `MqttLens.Authz.Scope` (`lib/mqtt_lens/authz/scope.ex`): struct with `roles` (names), `allow`, `deny` and `view` (lists of filters) and `checked`. The lists default to `[]` and `checked` defaults to `nil`, so the default scope sees nothing. `checked` is a closure that only `compile/2` and `narrow/2` make (private `seal/3`). It holds the filters in a checked, pre-split form (lists of levels). `visible?/2` uses only `checked` and ignores the `allow`, `deny` and `view` fields, which are for display and for `narrow/2`. The parts of a closure are not open to code, so a changed field cannot make the scope wider. `inspect/1` shows only `roles` (`@derive {Inspect, only: [:roles]}`), so no filter and no closure goes into a log. Build a scope only with `compile/2` and `narrow/2`.
- `MqttLens.Authz.compile(roles, user_groups)` returns a scope. A role applies when one of its groups equals one of the user's groups (exact string match). `allow` and `deny` are the joins of the filters of all applied roles. With no applied role, the scope sees nothing. Every role in the list is checked with `Role.check/1`, also a role that does not apply. If any role is invalid, or `roles` is not a proper list, the scope is empty (fail closed). It makes no atoms from input. A `user_groups` value that is not a proper list of strings (for example a string, `nil` or an improper list) also gives an empty scope. A bare `%{__struct__: Role}` map in `roles` is an invalid role. These inputs do not raise.
- `MqttLens.Authz.roles_for_groups(roles, user_groups)` returns the names of the applied roles (for M4). It shares `Role.applied/2` with `compile/2`, so the two agree on every input. If any role is invalid, it returns `[]`, so the M4 gate "no role, no session" fails closed.
- `MqttLens.Authz.visible?(scope, topic)` returns a boolean. It is `false` when the topic fails `Topic.validate_topic/1` (also for non-binary input). Otherwise it is `true` only when some allow filter matches, no deny filter matches and every view filter matches. Deny wins over allow. It reads only the `checked` closure: it calls the closure with the split topic, and the closure uses `Topic.matches_levels?/2` on the pre-split filters. It does not check a filter on each call (ml-1qx.2.1.2). It trusts `checked` only when it is a one-argument closure that is local to `MqttLens.Authz` (private `sealed?/1`, a few `Function.info/2` calls). A `%Scope{}` with no closure, with a closure from other code, or with another value in `checked` gives `false` for every topic (fail closed). Changed `allow`, `deny` or `view` fields do not change the result. The `$`-topic rule comes from `Topic.matches_levels?/2`.
- `MqttLens.Authz.narrow(scope, filter)` validates the filter with `Topic.validate_filter/1`. It returns `{:ok, scope}` with the filter added at the end of `view` and a new closure that also holds the split filter, or `{:error, topic_reason}` and the scope is not changed. If the scope has no valid closure, the new scope also has none and sees nothing. A view filter can only hide more topics, so `narrow/2` never makes `visible?/2` true for a topic that was false before.
- `MqttLens.Authz.PublishScope` (`lib/mqtt_lens/authz/publish_scope.ex`, as built, ml-orl.2) is the permission to send ([publish](/features/publish.md), section 1). It is a struct with `roles` (names of the applied roles) and `checked` (a closure, default `nil`, so the default value permits nothing). `inspect/1` shows only `roles`.
  - `compile(roles, user_groups)` always returns a `%PublishScope{}`. The `publish` filters and the `deny` filters come from all applied roles, also the `deny` filters of roles with no `publish` list. `allow` has no effect.
  - `permits?(publish_scope, topic)` returns a boolean and never raises. It is `true` only for a valid topic name that a `publish` filter matches and no `deny` filter matches. It trusts `checked` only when it is a one-argument closure that is local to `PublishScope`.
  - Only `MqttLens.Publish` calls it (ml-orl.7). No page calls `MqttLens.Publish` yet, so a user cannot send.
- Validation closes the fail-open risk of an invalid deny filter: every role is checked in `Role.new/1`, `compile/2` and `roles_for_groups/2`, every filter in `narrow/2`, and the closure and the topic in `visible?/2`. A hand-built `Role` or `Scope` also fails closed. The per-call cost of the filter check is gone (ml-1qx.2.1.2, PR #48): the filters are checked and split one time, in `compile/2` and `narrow/2`.
- Known nit (ml-1qx.2.1.2.1, open): `sealed?/1` checks only the module and the type of the closure. After a code reload that changes the closure code in `MqttLens.Authz`, a `Scope` that was stored before (for example in the session store) holds an old closure that passes this check. `visible?/2` then raises `BadFunctionError` and shows no topic. It does not return `false`. A new `Scope` works. The user sees nothing, so no data leaks, but the call raises instead of failing closed with `false`.
- Tests: unit tests (`test/mqtt_lens/authz_test.exs`) and property tests (`test/mqtt_lens/authz/scope_property_test.exs`): narrow never widens, deny wins over allow, a scope from no roles sees nothing, and the `$`-topic rule. Further tests use struct-literal `Role` values and hand-built `Scope` values (changed fields, no closure, a foreign closure, invalid filters, atom name, improper lists), and check that `visible?/2` does not validate filters on each call, and properties for `roles_for_groups/2` (agrees with `compile/2`, names are strings). Coverage is 100% for `Authz`, `Authz.Scope`, `Authz.Role` and `Authz.Topic`; see [testing](/architecture/testing.md).

## Where the check runs

The check runs on the server, before any data goes into a render:

- Tree: a node is listed only if the user can see at least one topic under it.
  Counts include only the visible topics. (Otherwise the counts leak hidden topics.)
- Shared trees (as built, ml-y05.35.2.2, PR #142): pages share a built tree only through
  `MqttLensWeb.TopicTreeCache`. The key is the full `scope.checked` of the view scope and the
  set of open nodes, so a result never goes to a page with a different access
  ([supervision tree](/architecture/supervision-tree.md), "TopicTreeCache"). A property test
  compares the shared tree with a direct access check for random roles
  (`test/mqtt_lens_web/live/topics_live_tree_cost_test.exs`).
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
  `resume`, `hold`, `release`, `collapse_list`, `expand_list`, `highlight_on`, `highlight_off`, `set_view`.
  No event changes broker state. The
  planned send events have their own rules ([publish](/features/publish.md), section 4).
- Tests send each event with a forbidden topic and check that no data is in the render.

## Event check and live checks (as built)

PR #112 (ml-dek.2), PR #117 (ml-dek.3) and PR #119 (ml-dek.4).

- `MqttLensWeb.LiveEvents.check/3` is the allow-list of the twelve events. `hold` and `release`
  (PR #149, [routes](/features/routes.md), "Message list and detail"), and `collapse_list` and
  `expand_list` (PR #185, "Minimized message list"), have no parameter and take no topic and no
  filter. The same is true for `highlight_on` and `highlight_off` (PR #189,
  [routes](/features/routes.md), "Highlight of updated topics"). Each event has a fixed set of keys. It drops only the keys that
  LiveView adds for the binding of that event. Each value is valid UTF-8 of at most 1 024 bytes, and `view` is `text`, `json` or `hex`.
- A rejected event logs `authz_denied` with `sub`, the event name (or `unknown`) and a fixed
  reason atom. It logs no parameter, no key and no unknown event name. A forbidden topic in
  `select_topic` and a bad view filter write no `authz_denied` line.
- `TopicsLive` calls `Authz.visible?/2` with the view scope before each `Store` read of a
  topic, also for each item of a `Dispatcher` batch.
- The highlight of updated topics (PR #189) uses only the topics of a batch that passed
  `Authz.visible?/2` on the view scope. A hidden topic lights up no row, also not the row of a
  closed parent node.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Testing](/architecture/testing.md)
3. [OIDC login](/features/oidc-login.md)
4. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
5. [Send payloads (publish)](/features/publish.md)
