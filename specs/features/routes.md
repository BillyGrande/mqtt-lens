---
type: feature
title: Routes and LiveViews
description: Route table, authentication per route, and the live_session rule.
status: draft
tags: [routes, liveview]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-23T21:20:00Z
x-mqttlens-source: docs/DESIGN.md §4.4
x-mqttlens-beads: [ml-6rc.2, ml-afc.12, ml-dek, ml-dek.5, ml-dek.6, ml-afc.9, ml-afc.11, ml-dek.3, ml-dek.4, ml-ljf, ml-y05.35.2.1, ml-y05.35.2.2, ml-40j.11]
---

# Routes and LiveViews

| Route | Auth | Notes |
|---|---|---|
| `/login` (login page) | none | GET only. Static page. See "Login page". |
| `/auth/login`, `/auth/callback` | none | Rate-limited per IP. |
| `/auth/logout` | session | DELETE with CSRF token. Rate-limited per IP. With no valid session: 303 to `/login`. |
| `/auth/logged-out` (local logout page) | none | GET only. Static page. Rate-limited per IP. See "Local logout page". |
| `/` (LiveView `TopicsLive`) | session | Tree, topic detail (with the message count), live updates. See "TopicsLive". |
| `/live` (LiveView socket) | session | `check_origin` on. Session from `connect_info`. |
| `/assets/*` | none | Static, digested files only. |
| `/healthz`, `/readyz`, `/metrics` | none | `OpsEndpoint` on port 9090 only. Not in the HTTPRoute. |

All other paths: 404. No JSON API. No LiveDashboard. No `/dev/*` routes in the release.

All LiveViews are in one `live_session :authenticated` with
`on_mount: [{MqttLensWeb.Auth, :require_session}]`. A LiveView outside this `live_session`
is a CI failure (a test lists the router's live routes). A request to a live route without a
valid session redirects to `/login`. This applies to `/` and to the LiveView socket connect.

# TopicsLive

## As built (ml-dek.3, PR #117, and ml-dek.4, PR #119)

`MqttLensWeb.TopicsLive` shows a view filter, a pause button, the topic tree, the topic detail
and a list of new messages. The elements are in `MqttLensWeb.TopicComponents`. All access
checks are on the server ([authorization](/features/authorization.md)).

Tree:

- `MqttLensWeb.TopicTree.children/3` gives the direct child levels of a node, with the number
  of visible topics at or under each child. Only visible topics count.
- The assigns hold the children of the root and of the open nodes, not the full topic list.
- As built (ml-y05.35.2.2, PR #142): the static render and the connected page get the tree only
  from `MqttLensWeb.TopicTreeCache`, which shares one build between pages with the same access
  and the same open nodes ([supervision tree](/architecture/supervision-tree.md),
  "TopicTreeCache"). The static render accepts a tree that is at most one `tree_interval_ms`
  old.
- A node shows at most 500 children. The rest shows as "N more".
- At most 50 nodes are open. `expand_node` works only for a node that is on the page and has
  children. An `expand_node` above the limit is ignored.
- A second `expand_node` of an open node closes it and the nodes below it.

Path attributes (ml-ljf, PR #126; owner decision 2026-12-23):

- `data-tree-node`, `phx-value-node` and `phx-value-topic` (tree and message list) hold the
  topic path with each CR as `+` (`MqttLensWeb.TopicTree.to_attribute/1`). An HTML parser
  changes a CR in an attribute to LF, so a raw CR does not come back to the server.
- `select_topic` and `expand_node` change each `+` back to CR
  (`MqttLensWeb.TopicTree.from_attribute/1`) before the access check and the `Store` read.
- This is not ambiguous: a topic name of a PUBLISH has no `+`, the ingest drops such a name,
  and `Authz.visible?/2` is false for it.
- `set_filter` does not change its value. There `+` is a wildcard.

View filter:

- `set_filter` narrows the session scope with `Authz.narrow/2`. A new filter replaces the old
  filter. An empty filter gives the session scope again.
- A bad filter shows a fixed error text. The view does not change.
- Open nodes stay open, with the counts of the new view scope. A node that the filter hides
  stays open and counts toward the 50.
- A new filter makes the message list empty. No test covers this point.
- A new filter that hides the selected topic gives the "not found" detail. It stays until the
  next selection.

Detail:

- The selected topic is only in the socket state. `handle_params` ignores all query
  parameters.
- A topic that the view scope hides, and a topic that the `Store` does not have, both give the
  same "Topic not found." detail.
- The detail shows the last message: the message count, size, QoS, retain, received time (UTC)
  and the payload as text, JSON or hex. A binary payload shows as hex in the text view. It
  also shows if the payload is cut or no longer in memory.

Live updates (only a connected page under the socket limit):

- The page subscribes to the `Dispatcher` before its first read of the tree and of the
  `Store`, and sets the heap
  limit ([resource safety](/architecture/resource-safety.md), "Process limits").
- For each batch, the page first removes the items that the view scope hides. A hidden item
  causes no `Store` read and no change.
- The message list is a LiveView stream of at most 200 entries, newest first. An entry has the
  topic, received time, size, QoS and retain, and no payload. The topic in an entry selects the
  topic. An item that the `Store` does not have any more gives no entry.
- A batch with the selected topic reloads the detail and the count.
- The page asks for the tree again at most one time in each interval. The option is
  `tree_interval_ms` of `config :mqtt_lens, MqttLensWeb.TopicsLive` (default 1 000 ms). The
  intervals of all pages start at the same times, so that they share the build. The tick
  accepts a tree that was built after the last change that the page got. With no new topic
  since the kept result, no tree is built.
- An `expand_node` or a `set_filter` asks for a tree at once. It builds only if no kept result
  has all topics of the `Store`.
- A resync (from the `Dispatcher`, from `resume`, or after a mailbox overload) makes the
  message list empty and reloads the detail and the tree.
- While paused, the page takes and drops batches and `:resync`. User events still work.
- Server messages do not touch the session, so they do not stop the idle timeout.

## Message count (owner decision 2026-12-12, D2, ml-dek.5)

- The topic detail shows the message count of the selected topic. The value comes from
  `Store.count/1` ([supervision tree](/architecture/supervision-tree.md), "Store").
- The count is the total number of messages that the `Store` stored for the topic since the
  `Store` started. It is not the number of stored history entries. It can be larger than
  `history_per_topic`.
- The count goes back to 0 when the `Store` restarts (also at app restart).
- `TopicsLive` reads and shows the count only after `Authz.visible?/2` is true for the topic.
  A forbidden topic gives no count in the render.
- The M6 task ml-dek.5 shows the count in the topic detail only. See concern 3 for the tree.

## Socket limit (owner decision 2026-12-12, D3, ml-dek.6)

Above the socket limit (4 sockets per session or 200 sockets in total), `TopicsLive` mounts and
shows only the fixed text `Too many open tabs. Close a tab and reload.` It does not subscribe
to the `Dispatcher`, reads no `Store` data and does not redirect. There is no new route. The
full rule is in [web security](/features/web-security.md), "LiveView limits: what the user
sees".

# Login page

Owner decision 2026-12-09 (D5, ml-afc.12). The MVP has its own simple login page.

- `GET /login` shows a static mqtt-lens page with the app name and one "Log in" button.
- The button starts the OIDC flow at `GET /auth/login` ([OIDC login](/features/oidc-login.md),
  "Login flow"). The button is a submit button in a form with `method="get"` and
  `action="/auth/login"`. `GET /auth/login` stays a GET route, as the login flow says.
- `/` without a valid session redirects to `/login`.
- The page is not a LiveView. It needs no session. It does not use session data.
- The page shows no user data. It does not use query parameters or cookies. The page is the
  same for each request.
- The page has the same response headers as all other HTML pages
  ([web security](/features/web-security.md)). It has no inline script and no inline style.
  The form target is on the app origin, so CSP `form-action 'self'` allows it.

# Local logout page

As built (ml-afc.9, PR #111): see [OIDC login](/features/oidc-login.md), "As built (ml-afc.9,
PR #111: login flow step 3)".

[OIDC login](/features/oidc-login.md) step 3 has local logout: `logout = "local"`, or
`logout = "auto"` and discovery has no `end_session_endpoint`.

- `DELETE /auth/logout` deletes the session and closes the sockets. Then it sends a 303
  redirect to `/auth/logged-out` (owner decision 2026-12-09, D6).
- RP-initiated logout uses `post_logout_redirect_uri` = `<app base URL>/auth/logged-out`
  (owner decision 2026-12-09, D7). Thus the user also comes to this page after the provider
  logout.
- `GET /auth/logged-out` shows a static page. The page tells the user that the mqtt-lens
  session has ended and that the OIDC provider session can still be active. This text is true
  after local logout and after RP-initiated logout. The page has a link to `/auth/login`. It
  does not redirect to `/auth/login`.
- The page is not a LiveView. It needs no session. It does not use session data.
- The page shows no user data. It does not use query parameters or cookies. The page is the
  same for each request.
- The page has the same response headers as all other HTML pages
  ([web security](/features/web-security.md)).

# Concerns and open questions

1. **Redirect after logout (closed, owner decision 2026-12-09, D6).** Local logout sends a
   303 redirect to `GET /auth/logged-out` (post/redirect/get), so a browser reload does not
   send the DELETE again. OIDC login step 3 states this.
2. **`post_logout_redirect_uri` (closed, owner decision 2026-12-09, D7).** The value is
   `<app base URL>/auth/logged-out`. The page text is correct after both kinds of logout.
   OIDC login step 3 states this.
3. **Message counts in the tree.** [Overview](/architecture/overview.md) goal 3 says "topic
   tree with message counts". D2 and ml-dek.5 put the count in the topic detail only. Open:
   must each tree node also show a count? A count on each node changes on each message, so
   each batch updates more of the tree. Proposal: the detail only for the MVP; the owner
   confirms.
4. **Reset of the count (D2).** After a `Store` restart the count starts at 0, and the user
   sees a smaller number than before. Retained messages arrive again at the next subscribe,
   so the count after a restart can start above 0.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [OIDC login](/features/oidc-login.md)
3. [Web security](/features/web-security.md)
4. [Supervision tree and data flow](/architecture/supervision-tree.md)
5. [Authorization](/features/authorization.md)
6. [Architecture overview](/architecture/overview.md)
