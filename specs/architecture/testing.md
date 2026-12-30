---
type: architecture
title: Tests
description: Test levels and what each level checks.
status: draft
tags: [testing]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
x-mqttlens-source: docs/DESIGN.md §11
x-mqttlens-beads: [ml-afc.12, ml-dek, ml-dek.8, ml-afc.10, ml-dek.1, ml-dek.9, ml-dek.7, ml-46y, ml-627.2, ml-40j.2, ml-40j.7, ml-4by, ml-40j.9, ml-40j.10, ml-y05.35.2.1, ml-y05.35.2.2, ml-627.3, ml-40j.11, ml-40j.14, ml-y05.35.3.1, ml-y05.35.3.2, ml-y05.35.3.3, ml-40j.16, ml-y05.35.3.4, ml-y05.35.1.5, ml-y05.35.1.3, ml-y05.35.1.6, ml-56g, ml-40j.17, ml-40j.18, ml-rre, ml-y05.35.2.5, ml-y05.35.2.4, ml-40j.20, ml-40j.22, ml-40j.21, ml-v7e.1, ml-v7e.2, ml-orl.7, ml-orl.18]
---

# Tests

| Level | What |
|---|---|
| Unit | Topic matcher, scope compilation, store limits, `Display.sanitize/1`, config validation. |
| Property | Matcher vs a simple reference implementation (`StreamData`). Random topics and filters, including `$`-topics. |
| LiveView | `Phoenix.LiveViewTest`: every event with a forbidden topic → no data in the render. Forged events. Unknown events. Long parameters. |
| Auth | Every live route redirects to login without a session. Socket connect without a session fails. Logout closes the socket. Idle and absolute expiry. Flow state used twice → rejected. Wrong `state` → 400. |
| Headers | CSP and all [web security](/features/web-security.md) headers on every response type. Cookie flags. |
| XSS corpus | Topic names and payloads with `<script>`, `<img onerror>`, `javascript:`, `"><svg onload>`, bidi overrides. Check that the rendered HTML contains only escaped text. Browser test (Playwright) that no script runs and the console has no CSP violation (M6, see "Browser test"). |
| Resource | Flood the store with unique topics and big payloads; check the limits and the memory. Slow client → resync, not memory growth. Atom count is constant after a flood. |
| Integration | EMQX + Keycloak in Docker Compose (realm import). Full login, tree, live updates. |

## Full login test (owner decision 2026-12-09, D8)

The M4 "full login" test of the Integration row runs against the real Keycloak of
`make integration`. It has two sides:

- App side: in the test process, with `Phoenix.ConnTest` and `Phoenix.LiveViewTest`. No real
  HTTP listener of the app and no browser are necessary. `recycle/1` carries the app cookies.
  The app cookies keep `Secure` and the `__Host-` prefix.
- Keycloak side: `:httpc` (OTP, no new dependency) with a cookie map that the test keeps
  itself. The test sends each cookie that it got, also a `Secure` cookie over
  `http://localhost`.
- The back-channel calls of the app (discovery, token, JWKS, userinfo) go to the real
  Keycloak.
- The test never removes `Secure` or the `__Host-` prefix to make the test work
  ([OIDC login](/features/oidc-login.md), "Test exception: http://localhost redirect URI").
- The full login test uses no browser. The Playwright browser test of M6 (see "Browser test")
  also logs in, through the real Keycloak login page.

## Browser test (owner decision 2026-12-12, D4, ml-dek.8)

The Playwright browser test is part of M6 (epic ml-dek, criterion 3). It does not wait for
stage 1b.

- `make e2e` runs it. It reuses the test stack of `make integration` (Keycloak and EMQX in
  Docker). It logs in with a test user through the real Keycloak login page, publishes the XSS
  corpus to EMQX, and opens `/` in Chromium.
- It selects each corpus topic and each payload view (text, JSON, hex), and waits for live
  updates.
- It passes only when no corpus payload runs (the marker that each payload would set is absent,
  and no dialog opens), the console has no error and no CSP violation, and the
  `securitypolicyviolation` listener got no event.
- It uses Chromium only. No other browser is installed.
- It runs in a separate CI job, not in `make check`. The job gets no secrets
  ([supply chain](/architecture/supply-chain.md), "Browser test dependencies").
- The Node files are in `e2e/` only. The app and the release do not use them.

### As built (ml-dek.8, PR #128)

Files and run:

- `make e2e` runs `scripts/ci/e2e.sh`. The script first checks the rules of
  [supply chain](/architecture/supply-chain.md), "Browser test dependencies". Then it starts
  `deploy/docker-compose.yml`, builds the app and the assets, installs the Node packages and
  Chromium, and runs the test. At the end it removes the containers and their volumes. After a
  failure it shows the container logs first.
- The XSS test is `e2e/tests/topics_xss.spec.ts` (Playwright 1.66.1, one worker, no retries).
- A second test, `e2e/tests/session_end.spec.ts` (ml-40j.9, PR #137), checks the browser when
  a session ends or the app is not available
  ([sessions](/features/sessions.md), "Socket lifetime"). A refused WebSocket writes a console
  error, so this test does not fail on console errors. It fails on page errors and CSP
  violations.
- `e2e/stack.exs` starts the app on `http://localhost:4000` with the test config loaders, the
  files of the Keycloak integration tests (fake values only) and the real broker. It publishes
  the corpus on request. The corpus and the expected views come from
  `test/support/mqtt_lens_web/xss_corpus.ex`. There is no second list.
- The workflow `.github/workflows/e2e.yml` runs `make e2e` for each pull request and each push
  to `main`.

What the XSS test does:

- It logs in as `dev-user`: the "Log in" button of the login page, then the Keycloak form.
- It publishes all items to the open page. Each hostile topic name is under `telemetry/dev/`
  and has the payload of the same corpus string. Each other payload has its own topic under
  `events/dev/`.
- For each item it opens the tree and clicks the topic. It finds the button by
  `phx-value-topic`, with the value of `MqttLensWeb.TopicTree.to_attribute/1` that
  `e2e/stack.exs` gives. It checks the detail topic, the message count, and the JSON, hex and
  text views. Then it publishes the item again and checks the count, the first entry of the
  message list and the text view.
- A missing tree button, a missing view or a wrong text makes the test fail.

The signs of a failure:

- An init script replaces `alert`, `confirm` and `prompt`. A call sets the marker.
- A dialog, a page error, a console error, a console line with "content security policy" or a
  `securitypolicyviolation` event.
- An element `script` without `src`, `iframe`, `object`, `embed`, `img`, `svg`, a link with a
  `javascript:` URL, or an `on*` attribute.

The test does not click a topic in the message list. It does not publish the invalid topic
names of the corpus.

### Message list scroll test (as built, ml-40j.14, PR #149)

`e2e/tests/topics_scroll.spec.ts` is part of `make e2e`. With the real Keycloak, EMQX and
Chromium, through `e2e/stack.exs`, it checks that the page and a held message list do not move
while messages and resyncs come in. It does not change the DOM. The LiveView test
`test/mqtt_lens_web/live/topics_live_scroll_test.exs` has the contract of the events and of the
selectors of the hold.

### Message list minimize test (as built, ml-40j.22, PR #185)

`e2e/tests/topics_minimize.spec.ts` is part of `make e2e`. It uses the real Keycloak, EMQX and
Chromium, through `e2e/stack.exs`, and does not change the DOM. It checks that `Minimize`
removes the list and makes the page shorter, that no list entry comes to the browser while the
tree and the detail stay live, that `Show` gives an empty list which is live again, that
`Minimize` ends a hold, and that the button works with the keyboard and keeps the focus. The
LiveView test `test/mqtt_lens_web/live/topics_live_minimize_test.exs` (part of `make check`)
has the contract of the events and of the selectors.

### Highlight test (as built, ml-v7e.1, PR #189)

`e2e/tests/topics_highlight.spec.ts` is part of `make e2e`. It uses the real Keycloak, EMQX and
Chromium, through `e2e/stack.exs`, and does not change the DOM. It reads the computed style of
each tree row in each frame. It checks that a new message lights up its row, or the closed
branch above it, for about one second and no other row; that no row lights up while the option
is off, also after a reload; that with reduced motion the row has one steady color; that the
button works with the keyboard and keeps the focus; and that topic names with quotes, brackets
or HTML text light up their rows. It fails on a page error, a console error, a CSP violation or
a dialog. The LiveView test `test/mqtt_lens_web/live/topics_live_highlight_test.exs` (part of
`make check`) has the contract of the events.

## XSS corpus and event tests (as built, ml-dek.7, PR #123)

These are LiveView tests in `make check`.

- The corpus is `MqttLensWeb.XssCorpus` (`test/support/mqtt_lens_web/xss_corpus.ex`). It has
  hostile topic names, invalid topic names and hostile payloads (also JSON, invalid UTF-8 and
  payloads or views above 64 KiB). The expected texts are written by hand from the
  [escape rule](/features/web-security.md). They do not come from `MqttLens.Display`.
- `test/mqtt_lens_web/live/topics_live_xss_test.exs` sends each item through the tree, the
  detail topic, the text, JSON and hex views and the message list: in the static render, the
  connected render and after `Dispatcher` batches. A harmless twin goes through the same steps.
  The elements and the attribute names must be the same as for the twin. No element has an
  `on*` attribute. No attribute has `javascript:`, `<`, `>` or a control or bidi character. No
  text has a raw control, bidi or zero-width character.
- One exception: `data-tree-node`, `phx-value-node` and `phx-value-topic` hold the topic path
  (with each CR as `+`, [routes](/features/routes.md)). In these three attributes the test
  permits only the exact path of the item.
- The JSON view shows C0 characters of a JSON string as JSON escapes (for example `\u001B`),
  not as `⟨U+001B⟩`.
- `test/mqtt_lens_web/live/topics_live_authz_test.exs` sends each of the six events with a
  forbidden topic or filter, and forged, unknown and long parameters, also as raw frames. It
  checks that a forged event changes nothing, logs `authz_denied` and does not stop the
  LiveView process. It also checks that a new filter removes hidden entries from the message
  list.
- The tests do not send event names that start with `lv:`. LiveView handles these before
  `handle_event/3`.
- Fixed (ml-46y, PR #131): the payload tests of `topics_live_xss_test.exs` failed at random in
  the step `:early_list`. The cause is proved, and it was in the test, not in `lib/`: the tree
  timer (10 ms in the test) could run before or after the `:early_list` render, so the item page
  and the twin page were different. Now the test sets a long interval for this step, renders
  `:early_list`, then sends the timer message `:tree_tick` itself and renders `:early_tree`. If
  `lib/` renames that message, this step fails.

## Deployment checks (as built)

- `test/scripts/helm_chart_test.exs` and `test/scripts/publish_workflow_test.exs` are part of
  `make check`. `make chart` checks the chart with no cluster
  ([deployment](/architecture/deployment.md), "Chart as built").
- The publish workflow runs only in a simulator, with no push
  ([supply chain](/architecture/supply-chain.md), "Publish workflow").
- The kind test installs the image and the chart on a cluster (see "Kind install test").
- A `:docker` test of the image starts the release with `nofile` 1073741816 (ml-4by, PR #136).
  `make integration` runs it. Docker cannot set a limit above `fs.nr_open`, so the
  `integration` workflow raises `fs.nr_open` on the runner to 2147483584 before
  `make integration`. A static test of the port table setting is part of `make check`.

## `/live` connect tests (as built, ml-40j.9, PR #137)

`test/mqtt_lens_web/live_socket_connect_test.exs` is part of `make check`. It checks the 403
cases of the upgrade ([sessions](/features/sessions.md), "Socket lifetime") and the size limit
of a message in fragments ([web security](/features/web-security.md), "Request limits").

## Kind install test (as built, ml-627.3, PR #141)

`make kind` runs `scripts/ci/kind.sh`. It needs Docker, kubectl, helm, openssl, curl and Node.
It is not part of `make check`. The workflow `.github/workflows/kind.yml` runs `make kind` for
each pull request and each push to `main`, with `contents: read` and no secrets.

The script makes a throwaway kind cluster with its own kubeconfig file, and removes only that
cluster. It never reads or changes the kubeconfig of the caller. It pushes nothing. The kind
binary has a fixed version and SHA-256, the node image and the other images are pinned by
digest, and the demo secrets are made at run time. The other files are in `deploy/kind`
(EMQX, Keycloak, a TLS proxy, probe pods, chart values, the browser script).

It proves:

- The namespace with Pod Security `restricted` refuses a privileged pod, and the pod of the
  chart becomes ready with the image of the digest.
- The app connects to EMQX.
- The root filesystem is read-only. Only `/app/tmp` is writable.
- NetworkPolicy ingress: only the proxy namespace connects to port 4000, and only the
  monitoring namespace to port 9090. Control: with an allow-all policy an other namespace
  connects.
- NetworkPolicy egress: the pod connects to the broker, but not to two targets that are not in
  the values.
- A plain `kubectl port-forward` sends the login back to `https://<public_host>`.
- In Chromium, through the TLS proxy: no session gives the login page, a wrong password gives
  no session, a login through Keycloak gives a session, a new topic shows live, and a topic
  that the role denies does not show.
- `helm upgrade` to a second image digest and `helm rollback` end with a ready pod that runs
  the correct image. Control: a digest that does not exist gives no ready pod.
- An anonymous broker works with a Secret that has no `mqtt_password`. Control:
  `anonymous = true` with an `mqtt_password` key gives no ready pod.

Limits: the test uses `insecure_http_issuer = true` for Keycloak. It installs the local chart
and image, not the published ones, and it verifies no signature. It uses the test proxy, not a
Gateway or an Ingress of the chart.

`test/scripts/kind_rules_test.exs` is part of `make check`. It checks the rules of the script
and of the workflow with fake commands, with no Docker and no cluster.

## Shared tree and waiting event tests (as built, PR #140 and #142)

- `test/mqtt_lens_web/live_limits_mailbox_test.exs` checks the limit of the waiting events.
- `test/mqtt_lens_web/live/topics_live_tree_cost_test.exs` checks the builds of the shared
  topic tree. A property test compares the shared tree with a direct access check for random
  roles.

## Log, socket limit and JSON view tests (as built, PR #179 to #181)

- `test/mqtt_lens/log_filter_labels_test.exs` checks the process labels and the unexpected
  messages of a supervisor in the log.
- `test/mqtt_lens_web/live_limits_user_test.exs` checks the limit of sockets of a user and the
  heap limit of a refused socket.
- `test/mqtt_lens/display_json_source_test.exs` and
  `test/mqtt_lens_web/live/topics_live_json_notice_test.exs` check the duplicate keys, the
  source numbers and the notice of the JSON view.

## Metrics, notice, parser and page tests (as built, PR #144 to #153)

These tests are part of `make check`:

- `test/mqtt_lens_web/metrics_test.exs` and `store_limit_log_test.exs`: `/metrics` and the
  `store_limit` log.
- `test/mqtt_lens/broker_status_test.exs` and `live/topics_live_notice_test.exs`: the broker
  state and the notices.
- `test/mqtt_lens/log_filter_rest_test.exs`: the crash lines of a `Task`, a plain process and
  an HTTP request.
- `test/mqtt_lens/broker/emqtt_parse_test.exs` and `test/scripts/patch_deps_test.exs`: the emqtt
  patch ([supply chain](/architecture/supply-chain.md), "Patch of emqtt"). The script test
  uses its own Hex registry on the computer, made only from `mix.lock`, with an empty Hex home.
  It does not use `~/.hex/cache.bin` (ml-56g, PR #160).
- `test/mqtt_lens_web/controllers/entry_pages_test.exs`: the pages before the login.

## Login, request ID and partial refusal tests (as built, PR #155, #157, #158 and #161)

These tests are part of `make check`:

- `test/mqtt_lens/broker_partial_refusal_test.exs` and
  `test/mqtt_lens_web/live/topics_live_partial_notice_test.exs`: a broker that refuses a part of
  the subscribe roots.
- `test/mqtt_lens_web/request_id_test.exs`: the request ID of a client.
- `test/mqtt_lens_web/controllers/auth_relogin_test.exs`: a new login and the earlier session.
- `test/mqtt_lens/auth/oidc_jwks_refresh_test.exs`: a slow or failed JWKS refresh.

## JWKS document tests (as built, ml-0yr, PR #164)

`test/mqtt_lens/auth/oidc_jwks_document_test.exs` is part of `make check`. It checks which JWKS
documents the provider worker accepts, at the first load and at a refresh
([OIDC login](/features/oidc-login.md), "JWKS documents").

## Coverage gate (as built, ml-1qx.2, ml-dek.1, ml-afc.10, ml-dek.9, ml-orl.7)

- `scripts/ci/coverage.sh` is part of `make check`. It runs `mix test --cover` and reads the summary. It can also read a saved report: `coverage.sh REPORT`.
- It passes only when each of these 23 modules shows exactly `100.00%`:
  - `MqttLens.Authz`, `MqttLens.Authz.Scope`, `MqttLens.Authz.Role`, `MqttLens.Authz.Topic`
  - `MqttLens.Display`
  - `MqttLens.Auth.Sessions`, `MqttLens.Auth.Flows`, `MqttLens.Auth.Oidc`,
    `MqttLens.Config.Oidc`, `MqttLensWeb.Auth`, `MqttLensWeb.AuthController`
  - `MqttLensWeb.LiveEvents`, `MqttLensWeb.TopicTree`, `MqttLensWeb.LiveLimits`,
    `MqttLensWeb.TopicTreeCache`
  - for sending (ml-orl.7, PR #200): `MqttLens.Authz.PublishScope`, `MqttLens.Audit`,
    `MqttLens.Publish`, `MqttLens.Publish.Limits`, `MqttLens.Publisher`,
    `MqttLens.Publisher.Client`, `MqttLens.Publisher.Client.Emqtt`, `MqttLens.Broker.Connection`
- It fails closed: a module that is missing from the report fails. It also fails when `mix test --cover` fails.
- `mix.exs` sets `test_coverage: [summary: [threshold: 0]]`. `mix test --cover` has no global threshold, so `coverage.sh` is the only coverage gate.
- `test/scripts/coverage_test.exs` proves both fail cases (module below 100% and module missing).
- Only the unit tests count. The `:integration` tests run in `make integration` only.

# Citations

1. [Web security](/features/web-security.md)
2. [Supply chain](/architecture/supply-chain.md)
3. [OIDC login](/features/oidc-login.md)
