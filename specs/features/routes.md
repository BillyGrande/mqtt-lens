---
type: feature
title: Routes and LiveViews
description: Route table, authentication per route, and the live_session rule.
status: draft
tags: [routes, liveview]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-29T12:54:01Z
x-mqttlens-source: docs/DESIGN.md §4.4
x-mqttlens-beads: [ml-6rc.2, ml-afc.12, ml-dek, ml-dek.5, ml-dek.6, ml-afc.9, ml-afc.11, ml-dek.3, ml-dek.4, ml-ljf, ml-y05.35.2.1, ml-y05.35.2.2, ml-40j.11, ml-y05.35.3.3, ml-40j.14, ml-40j.15, ml-40j.16, ml-y05.35.3.4, ml-40j.17, ml-bf6, ml-y05.35.2.3, ml-40j.19, ml-y05.35.2.5, ml-40j.20, ml-40j.22, ml-40j.21, ml-v7e.1, ml-v7e.2, ml-orl.6, ml-orl.5, ml-orl.17]
---

# Routes and LiveViews

| Route | Auth | Notes |
|---|---|---|
| `/login` (login page) | none | GET only. Static page. See "Login page". |
| `/auth/login`, `/auth/callback` | none | Rate-limited per client ([web security](/features/web-security.md), "Request limits"). `/auth/login` has the optional query parameter `send`: with the exact value `1`, sending on and `require_fresh_login = true`, the login request has `max_age` (as built, ml-orl.6; [OIDC login](/features/oidc-login.md)). Else it has no effect. |
| `/auth/logout` | session | DELETE with CSRF token. Rate-limited per client. With no valid session: 303 to `/login`. |
| `/auth/logged-out` (local logout page) | none | GET only. Static page. Rate-limited per client. See "Local logout page". |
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

`MqttLensWeb.TopicsLive` shows a view filter, a pause button, a highlight button, the topic tree,
the topic detail and a list of new messages. The elements are in `MqttLensWeb.TopicComponents`. All access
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

Live updates (only a connected page under the socket limits):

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
  message list empty (not a held list, see "Message list and detail"; a minimized list stays
  as it is, see "Minimized message list") and reloads the detail
  and the tree. It makes the view of the payload again only when the entry of the selected
  topic changed: a new message (new `seq`), or a payload that eviction removed. It always
  reads the message count again (ml-y05.35.2.3).
- While paused, the page takes and drops batches and `:resync`. User events still work.
- Server messages do not touch the session, so they do not stop the idle timeout.

## Notices (as built, ml-y05.35.3.3, PR #144, and ml-y05.35.3.4, PR #155)

The page shows a notice in an element with `role="status"`. Each notice has a fixed text with
no host name, subscribe root, reason text of the broker or number of topics.

| State | Text |
|---|---|
| Not connected | `The app is not connected to the MQTT broker. The data on this page can be old.` |
| All roots refused | `The MQTT broker refused the subscription. No topics come in.` |
| Connected, but a part of the roots refused | `The MQTT broker refused a part of the subscription. Some topics do not come in.` |
| The `Store` has `max_topics` topics or more | `The topic limit is reached. New topics do not show.` |

- The static render has the notices. A connected page gets the changes of `Broker.status/0`
  and also reads the broker state and the topic count again each 2 s. A notice goes away when
  the state is good again.
- At most one notice is about the connection. The page reads `Broker.partly_refused?/0` only
  when `Broker.status/0` is `:connected`.
- A read waits for no process. A change of a notice builds no tree. Pause has no effect on the
  notices.

## Message list and detail (as built, ml-40j.14, PR #149)

- The message list has its own scroll area with a fixed height, so it does not change the
  length of the page. The topic detail has a fixed height too, so a new payload does not move
  the page. The list and the detail can get the keyboard focus.
- When the user scrolls down in the list, `assets/js/app.js` sends `hold`. It sends it again at
  the earliest after 1 s if the state did not change. The page uses no `phx-hook`.
- No batch and no resync changes a held list. The detail, the tree and the notices stay live.
  The server keeps no message for the list: it only records that it missed a change.
- A held list shows the text `The message list waits while you read.` and the button
  `Show new messages` (`release`). After a missed change, `release` makes the list empty, as
  `resume` does. Else it keeps the list. A live list shows its top.
- `pause` ends the hold, and a paused page ignores `hold`. A new view filter ends the hold.
- `hold` and `release` are in the allow-list of `MqttLensWeb.LiveEvents` and have no
  parameter of their own.

## Minimized message list (as built, ml-40j.22, PR #185)

- The row of the title `New messages` has one button: `Minimize` (`collapse_list`) on an open
  list, `Show` (`expand_list`) on a minimized list. It is one element in both states, so it
  keeps the focus, and it works with the keyboard. Its text gives the state. It has no
  `aria-expanded` and no `aria-controls`.
- A minimized list has only its title and its button. The list, its entries, the hold text and
  `Show new messages` are not on the page.
- While the list is minimized, a batch and a resync read no `Store` history for it and send no
  entry to the browser. The detail, the tree and the notices stay live.
- `collapse_list` ends a hold and makes the list empty. `hold` has no effect on a minimized
  list.
- `expand_list` shows an empty list. The list then gets only the messages that come after it.
- Pause and minimize are independent. `expand_list` on a paused page shows an empty list, which
  stays empty until `resume`.
- A new view filter does not change the state: a minimized list stays minimized.
- `collapse_list` on a minimized list and `expand_list` on an open list have no effect.
- The server keeps the state only in the LiveView. The page does not remember it: after a
  reload or a new connection the list is open.
- Both events are in the allow-list of `MqttLensWeb.LiveEvents` and have no parameter of their
  own.

## Highlight of updated topics (as built, ml-v7e.1, PR #189)

- The row of the pause button has a second button: `Highlight updates` (`highlight_on`) or
  `Stop highlight` (`highlight_off`). The highlight is off by default. The button is one element
  in both states, so it keeps the focus, and it works with the keyboard. Its text gives the
  state.
- While it is on, the tree rows of the topics that get messages light up. The row of a topic is
  the topic itself, or its first prefix that is not an open node (`TopicTree.row/2`).
- Only visible topics count ([authorization](/features/authorization.md)). The page sends the
  rows at the tree tick as one `highlight` event with the key `nodes`, never an empty list
  ([supervision tree](/architecture/supervision-tree.md), "Data flow for one message"). The
  limit is in [resource safety](/architecture/resource-safety.md), "Process limits".
- `pause`, `set_filter` with a valid filter, `highlight_off` and the open or close of a node
  drop the rows that wait. A second `highlight_on` keeps them. A paused page drops its batches,
  so no row lights up. A resync adds no row. A minimized message list has no effect on the
  highlight.
- `assets/js/app.js` shows the highlight with a Web Animation of the background color for
  900 ms. With reduced motion, the color is steady for the same time. The page compares
  `data-tree-node` values and never puts a topic name into a selector. A node with no row on
  the page is ignored. When LiveView uses a row for a different node, its animation stops (no
  test covers this point).
- The server keeps the state only in the LiveView. The page does not remember it: after a
  reload or a new connection the highlight is off.
- Both events are in the allow-list of `MqttLensWeb.LiveEvents` and have no parameter of their
  own.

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

## Socket limits (owner decision 2026-12-12, D3, ml-dek.6)

Above a socket limit (4 sockets per session, 8 sockets per user over all sessions, or 200
sockets in total; the numbers are the defaults), `TopicsLive` mounts and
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

## One layout before the login (as built, ml-40j.15, PR #153)

`/login`, `/auth/logged-out` and the 403 page of the login use one layout,
`MqttLensWeb.EntryComponents`: a panel with the text and one action, and a drawing.

- The drawing is an inline SVG. It is decoration (`aria-hidden`). It has only neutral example
  topics and takes no value from the request or the session. It has no script and no inline
  style; the styles are in the app CSS.
- The login page also says that mqtt-lens only reads and never sends a message to the broker.
  The logged-out page has the link `Log in again`. The 403 page has a link back to `/login`.
- The default page title is `mqtt-lens`.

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
