---
type: feature
title: OIDC login
description: Provider requirements, OIDC config values and the Authorization Code + PKCE login flow for any OIDC provider.
status: draft
tags: [auth, oidc, security]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-29T12:54:01Z
x-mqttlens-source: docs/DESIGN.md §4.1-4.2
x-mqttlens-beads: [ml-6rc.1, ml-afc.2, ml-afc.12, ml-afc.1, ml-afc.4, ml-afc.7, ml-afc.8, ml-afc.9, ml-afc.10, ml-y05.35.1.3, ml-y05.35.1.6, ml-40j.17, ml-40j.18, ml-s9y, ml-40j.19, ml-orl.6, ml-orl.5, ml-orl.17]
---

# OIDC login

The app works with each OpenID Connect provider that meets the provider requirements below.
The app has no provider-specific code. Keycloak is the reference and test provider
([decision 0013](/decisions/0013-broker-and-provider-agnostic.md)).

# Provider requirements

The provider must:

1. Publish an OpenID Provider Configuration document at `<issuer>/.well-known/openid-configuration`
   over `https://`. The app gets all endpoints from this document (discovery). The app has no
   hard-coded endpoint path. Each endpoint URL in the document (`authorization_endpoint`,
   `token_endpoint`, `userinfo_endpoint`, `jwks_uri`, `end_session_endpoint`) must start with
   `https://`. If one endpoint URL does not start with `https://`, startup fails (fail closed,
   T13). The only exception: `insecure_http_issuer = true` **and** the issuer is `http://` (test
   and development only, see "Test and development exception: http issuer"). With an `https://`
   issuer, an `http://` endpoint URL always stops startup, also when the key is `true`.
   The app sends each request to the provider (discovery, JWKS from `jwks_uri`, token, userinfo)
   over TLS with a certificate check and a host name check. The exception above is the only case
   with no TLS.
   For a discovery document that the app cannot read, see "Discovery at startup".
2. Put an `issuer` value in the discovery document that is equal to the configured `issuer`
   (exact string match). If it is not equal, startup fails (fail closed, T13 mix-up).
3. Support the Authorization Code flow with PKCE `S256`.
4. Support a confidential client with `client_secret_basic` or `client_secret_post`. The app
   selects the method from discovery (see "Token endpoint authentication").
5. Sign ID tokens with RS256, PS256 or ES256, and publish the keys at `jwks_uri`.
6. Accept one exact redirect URI: `https://<host>/auth/callback`. No wildcards. The only
   exception: `insecure_http_issuer = true` **and** the redirect URI is
   `http://localhost:<port>/auth/callback` or `http://127.0.0.1:<port>/auth/callback` (test
   only, see "Test exception: http://localhost redirect URI").
7. Send the group claim (see `groups_claim`) in the ID token or in the userinfo response.
   Only the provider administrator can set the values of this claim (deployment requirement,
   T13). The user cannot edit them.

The provider can also:

- Publish `end_session_endpoint`. Then logout is RP-initiated logout. If not, logout is local only.
  For RP-initiated logout, the provider must accept the exact `post_logout_redirect_uri`
  `<app base URL>/auth/logged-out` (see "Redirect URI and post-logout URI of the app").
- Publish `userinfo_endpoint`. This is necessary only when `groups_source = "userinfo"`.

The provider (or the IdP behind it) enforces MFA. The app does not.

# Config values

All values are in the `[oidc]` table of the mounted config file. They are deployment values.
They are not in this repository ([decision 0010](/decisions/0010-oidc-provider-deployment-value.md)).
An unknown key stops startup (fail closed).

| Key | Default | Rule |
|---|---|---|
| `issuer` | (required) | `https://` URL. An `http://` issuer stops startup, except when `insecure_http_issuer = true`. |
| `client_id` | (required) | The ID token `aud` must contain this value. `azp`, when present, must be equal to it. |
| `client_secret_file` | (required) | Path of the mounted secret file. The secret is not in the config file. |
| `scopes` | `["openid"]` | `openid` must be in the list. Some providers need one more scope to send the group claim (for example `groups` or `profile`). |
| `groups_claim` | `"groups"` | Name of the top-level claim that holds the groups. Any string, also a namespaced claim name such as `https://example.org/groups`. **Deployment requirement (T13):** the claim must be one that only the provider administrator can set, for example group membership or app roles. Never use a claim that the user can edit, for example a user profile attribute, `email`, `name` or `preferred_username`. With such a claim, a user can give a role to themself. |
| `groups_source` | `"id_token"` | `"id_token"` or `"userinfo"`. The place where the app reads `groups_claim`. |
| `logout` | `"auto"` | `"auto"`: RP-initiated logout if discovery has `end_session_endpoint`, else local logout. `"local"`: always local logout. |
| `insecure_http_issuer` | `false` | Boolean. **Unsafe for production. Test and development only.** `true` lets the app use an `http://` issuer. See "Test and development exception: http issuer". |

There is no config key for the token endpoint authentication method. The app selects it from
discovery (see "Token endpoint authentication").

## Redirect URI and post-logout URI of the app

Owner decision 2026-12-09 (D1 and D7, ml-afc.12). There is no config key for these values.

- The app base URL is the URL of the Phoenix endpoint (`url` config): the scheme, the host and
  the port. The port is in the URL only when it is not the default port of the scheme.
- The redirect URI is `<app base URL>/auth/callback`.
- The `post_logout_redirect_uri` is `<app base URL>/auth/logged-out`.
- In production, `config/runtime.exs` sets the endpoint `url` to scheme `https`, host
  `public_host`, port 443. Thus production always gives
  `https://<public_host>/auth/callback` and `https://<public_host>/auth/logged-out`.
- An `http://` loopback redirect URI can come only from a non-production endpoint `url` (the
  `make integration` test config). See "Test exception: http://localhost redirect URI".
- `MqttLens.Config.Oidc` makes these values and checks them at startup: rule 6 of "Provider
  requirements" and the rules of the test exception. A failed check stops startup (fail
  closed). `config/runtime.exs` calls this check in production. Tests call it directly.

## Discovery at startup

Owner decision 2026-12-09 (D3, ml-afc.12, closes concern 3).

- Wrong discovery content stops the app (fail closed). Wrong content is: an `issuer` that is
  not equal to the configured issuer (rule 2), an endpoint URL that is not `https://` outside
  the http issuer exception (rule 1), or no supported token endpoint authentication method
  ("Token endpoint authentication"). This rule applies to each discovery document that the app
  reads, at startup and after a retry.
- A discovery document that the app cannot read (network error, timeout, HTTP error) does not
  stop the app. The provider worker tries again with backoff. Until a discovery document
  passes all checks:
  - `/readyz` returns 503.
  - `GET /auth/login` returns 503. `GET /auth/callback` returns 503 to a request with a flow
    cookie, and 400 to a request with none. The app makes no flow state and sends no request
    to the provider endpoints.
- Reason: a short provider outage and the image test (issuer `https://idp.test`, no network)
  must not give a crash loop.

### As built (ml-afc.4, PR #101: D3 and D4)

`MqttLens.Auth.Oidc` is the provider worker (a GenServer). The code agrees with the rules above:

- The library is `oidcc` 3.9.2 only. The app does not use `oidcc_plug` (D4). The flow state
  stays in `Auth.Flows`.
- `MqttLens.Application` starts the worker only when the app env `:oidc` is set (production, by
  `config/runtime.exs`). In the `:test` env the worker is not a child; tests start it with
  `start_supervised`.
- Bad discovery content (D3) stops the worker. The supervisor then shows the error and the
  restart rules of OTP apply.
- A discovery document that the app cannot reach (network error, timeout, HTTP error) does not
  stop the worker. The worker tries again with backoff (1 s to 60 s by default). Until
  discovery and the JWKS load succeed, `/readyz` returns 503.
- The JWKS refresh on an unknown `kid` runs at most one time in 60 s. The 60 s count starts at
  the last JWKS load, and the first load at startup counts as a load. A refresh inside the 60 s
  gives no new request.
- All provider requests (discovery and JWKS) use TLS with `verify: :verify_peer`, the OS CA
  store (`:public_key.cacerts_get/0`) and a host name check
  (`:public_key.pkix_verify_hostname_match_fun(:https)`). The request timeout is 10 s. The http
  issuer exception below is the only case with no TLS.

### JWKS refresh in the callback (as built, ml-y05.35.1.6, PR #161)

The callback asks the provider worker for the refresh with one call.

- The limit of the call is the request timeout of the worker and 1.5 s (11.5 s with the default
  of 10 s). The worker option `:request_timeout_ms` sets the request timeout. Production does
  not set it.
- A call that fails does not end the callback process. The call message has no `kid`.

| Case | Status | Log event |
|---|---|---|
| The refresh gives no key that agrees (the load fails and the cached keys stay, or the 60 s are not over) | 400 | `login_failed` |
| The worker does not answer in the limit of the call, or it stops during the call and a process has its name after that | 400 | `login_failed` |
| The worker is not there | 503 | none |
| The worker stops during the call and no process has its name after that | 503 | none |

### JWKS documents (as built, ml-0yr, PR #164)

These rules apply to the first load and to each refresh.

- The provider worker accepts a JWKS document only as a key set (RFC 7517, section 5) with one
  usable key or more. A usable key is an item that the JOSE library reads as one key.
- The worker removes each unusable item. It caches only the usable keys.
- Each other document is a failed load, also a single key that is not in a key set, an array, a
  key set with no usable key, and a document for which the library raises an error.
- After a failed load the cached keys stay.
- At the first load a failed load does not stop the worker. The worker is not ready and tries
  again with backoff. Wrong JWKS content is not wrong discovery content (D3).
- The reason of a failed load is an atom. It has no content of the document. The warning of the
  first load shows it.

## Test and development exception: http issuer

Owner decision 2026-12-08 (ml-6rc.1.1, option B). The reference setup (`make integration`) and
the beta Docker Compose file run Keycloak with no TLS. For these setups only, the app has one
written exception to the `https://` rule.

- The key `insecure_http_issuer` is `false` by default. Only an explicit `true` in the config
  file turns the exception on. No environment variable, default or build flag turns it on.
- When the key is `true` and the issuer is `http://`, the app accepts the `http://` issuer. It
  also accepts `http://` endpoint URLs in the discovery document of this issuer. All other checks
  do not change (discovery `issuer` match, signature, `alg`, `iss`, `aud`, `azp`, `exp`, `iat`,
  `nonce`, PKCE, `state`).
- When the key is `true` and the issuer is `https://`, the key does not change the `https://`
  rule. Each endpoint URL in the discovery document must be `https://`, else startup fails. All
  provider requests use TLS with certificate and host name checks (Provider requirements, rule 1).
- When the key is `true`, the app logs a warning at each startup, at level `:error`, before it
  accepts requests. The warning text starts with `INSECURE:` and says that OIDC traffic has no
  TLS, that an attacker on the network can read or change tokens, and that the setting is unsafe
  for production. The app logs this warning also when the issuer is `https://`.
- When the key is `true` and the issuer is `http://`, the CSP `form-action` has the `http://`
  origin of the issuer (scheme, host and port, for example `http://<host>:8080`). It also has
  the `http://` origins (scheme, host and port) of `authorization_endpoint` and
  `end_session_endpoint` from discovery ([Web security](/features/web-security.md)). Then the
  browser does not block the redirect to the provider at login or at RP-initiated logout. When
  the key is `false`, `form-action` has only `https://` origins.
- The README BETA notice names `insecure_http_issuer` and says that it is unsafe for
  production.
- The Docker Compose file of the beta and the `make integration` setup are the only files in
  this repository that set `insecure_http_issuer = true`. Production config examples
  never set it.

Follow-up ml-627.1 (before M8 passes) replaces this exception: a local CA in Docker Compose and
a Keycloak certificate that the app trusts. Then the key is removed.

### As built (ml-afc.1, PR #81)

The code agrees with the rules above, with these differences and limits:

- The key is checked in `MqttLens.Config` (`lib/mqtt_lens/config.ex`), not yet in
  `MqttLens.Config.Oidc` (ml-afc.3 moves it). `[oidc]` has two known keys: `issuer` and
  `insecure_http_issuer`. Each other `[oidc]` key stops startup for now. A value that is not a
  boolean stops startup. `load!/2` returns `:insecure_http_issuer` (`true` only for an explicit
  `true`) and `:issuer_origin`.
- The issuer can have a path. `:issuer_origin` has the scheme, the host and the port only. The
  port is not in it when it is the default port of the scheme (443 for `https`, 80 for `http`).
  The code does not check the discovery document, the endpoint URLs or the redirect URI yet
  (ml-afc.3, ml-afc.4).
- `config/runtime.exs` puts the two values in the app env keys `:oidc_origin` and
  `:oidc_insecure_http_issuer` in production only. `MqttLens.Application.start/2` calls
  `MqttLens.Config.log_startup_warning/1` before `Supervisor.start_link/2`. In a non-production
  build the key is not read from the config file, so the warning does not run unless the app env
  key is set (the `make integration` config, ml-afc.10).
- The warning has the fixed text "INSECURE: oidc.insecure_http_issuer is true. The OIDC traffic
  may run without TLS. ... This is unsafe. Do not use it in production.", level `:error`, and the
  metadata `event: :oidc_insecure_http_issuer`. It has no config value, also no issuer origin.
  The text says "may run without TLS" because the key also applies to an `https://` issuer.

## Test exception: http://localhost redirect URI

Owner decision 2026-12-09 (ml-afc.2, closes concern 6 for M4). The test realm of
`make integration` has the redirect URI `http://localhost:4000/auth/callback`. The app runs
with no TLS in this setup. For this setup only, rule 6 has one narrow exception.

- The exception applies only when `insecure_http_issuer = true`. It has no config key of its
  own. When the key is `false`, each `http://` redirect URI stops startup.
- The host of the redirect URI must be exactly `localhost` or `127.0.0.1`. The scheme is
  `http`, the path is `/auth/callback`, any port. No other host, no other loopback form (for
  example `[::1]` or `127.0.0.2`), no wildcards.
- Each other `http://` redirect URI stays refused, also when `insecure_http_issuer = true`.
  The app does not start with it (fail closed).
- The cookies do not change. `__Host-mlens` and `__Host-mlens-flow` stay `Secure` with the
  `__Host-` prefix ([sessions](/features/sessions.md)). Browsers treat `http://localhost` as a
  secure context, so they accept these cookies there. The app never removes `Secure` and never
  removes the `__Host-` prefix to make the test work.
- The `INSECURE:` startup warning of the http issuer exception also covers this exception.
- The LiveView socket `check_origin` follows the same rule. Owner decision 2026-12-09 (D2,
  ml-afc.12): when `insecure_http_issuer = true` and the redirect URI is an `http://` loopback
  URI, the app adds one origin to the list: the exact origin (scheme, host and port) of the
  redirect URI. The app does not add the other loopback host, because the `__Host-` cookie is
  host-only. The `check_origin` list in the config file stays `https://` only
  ([Web security](/features/web-security.md), "Cross-site protection").
- The exception is only for the `make integration` login test. Production config examples
  never use an `http://` redirect URI.

Removal: follow-up ml-627.1 removes this exception together with `insecure_http_issuer`, before
the M8 security review passes. With the local CA of ml-627.1, the app runs over `https://` in
the test setup, and the test realm redirect URI becomes `https://<host>/auth/callback`.

## Token endpoint authentication

The app reads `token_endpoint_auth_methods_supported` from discovery and selects the method:

1. If the list contains `client_secret_basic`, or if the list is not in the document, use
   `client_secret_basic`. (OpenID Connect Discovery 1.0 gives `client_secret_basic` as the
   default when the list is not there.)
2. Else, if the list contains `client_secret_post`, use `client_secret_post`.
3. Else, startup fails (fail closed). The log names the methods that the provider supports.

## Group claim values

- The claim value must be a list of strings, or one string. One string is a list with one item.
- Any other value (a number, a map, a list with a non-string item) gives no groups. The result
  is no role, then a 403 page (fail closed).
- If the claim is missing, the user has no groups. The result is a 403 page.
- The app compares group values with the `groups` of each role: exact and case-sensitive
  ([authorization](/features/authorization.md)). The app does not change the values. Because
  of this, the role config must use the same format as the provider. Examples:
  - Keycloak with "full group path" on: `/mqtt-lens/dev`.
  - Entra ID: group object IDs (GUIDs), for example `00000000-0000-0000-0000-000000000001`.
  - Other providers: plain group names, for example `mqtt-lens-dev`.

## Known limit: Entra ID group overage

When an Entra ID user is in too many groups, Entra ID does not put the `groups` claim in the
token. It puts an overage reference (`_claim_names`, `_claim_sources`) in its place. The app
does not follow this reference and does not call Microsoft Graph. Because of this, this user
has no groups and gets a 403 page (fail closed).

Ways to prevent this (deployment choice):

- In Entra ID, send only the groups that are assigned to the application.
- Use Entra ID app roles and set `groups_claim = "roles"`.

# Login flow

The user starts at `GET /login`, the login page of the app (owner decision 2026-12-09, D5). The
page has one "Log in" button. The button starts step 1 ([routes](/features/routes.md), "Login
page"). `/` without a session redirects to `/login`.

1. `GET /auth/login`
   - Make `state` (256 bit), `nonce` (256 bit), and a PKCE verifier with `:crypto.strong_rand_bytes/1`.
   - Keep them in `Auth.Flows` (ETS, TTL 5 min, max 10 000 entries; when full, return 503).
   - Set cookie `__Host-mlens-flow` = flow ID (HttpOnly, Secure, SameSite=Lax, Max-Age=300).
   - Redirect to the `authorization_endpoint` from discovery with `response_type=code`,
     `scope` = the configured `scopes`, and `code_challenge_method=S256`.
   - With `publish.enabled = true`, `require_fresh_login = true` and the query `send=1`, the
     request also has `max_age` ("As built (ml-orl.6, PR #197: sending)").
2. `GET /auth/callback?code&state`
   - Get the flow by cookie, then delete it (one use only).
   - Compare `state` with `Plug.Crypto.secure_compare/2`. If it does not match, return 400 and log `login_failed`.
   - Exchange the code at the `token_endpoint` with `oidcc` (back channel, TLS with certificate and host name checks, 10 s timeout).
   - Check the ID token:
     - signature with JWKS from `jwks_uri` (TLS with certificate and host name checks; cached by the oidcc provider worker; refreshed on an unknown `kid`, at most one refresh in 60 s counted from the last load)
     - `alg` in {RS256, PS256, ES256}; never `none`, never HS*
     - `iss` = the configured issuer (exact match)
     - `aud` contains `client_id`; `azp` = `client_id` when present
     - `exp`, `iat` with max 60 s clock skew
     - `nonce` = the flow nonce
   - Get the groups:
     - `groups_source = "id_token"`: read `groups_claim` from the checked ID token.
     - `groups_source = "userinfo"`: call `userinfo_endpoint` one time with the access token
       (back channel, TLS with certificate and host name checks, 10 s timeout). The userinfo `sub` must be
       equal to the ID token `sub`. If not, or if the call fails, return the 403 page and log
       `login_failed`. Read `groups_claim` from the userinfo response.
     - The app accepts only a JSON userinfo response (`Content-Type: application/json`). A
       signed or encrypted userinfo response (`application/jwt`) or any other content type
       gives the 403 page and the log event `login_failed` (fail closed). The provider must
       send JSON userinfo when `groups_source = "userinfo"`.
   - Map the groups to roles ([authorization](/features/authorization.md)). **No role → 403 page, no session.**
   - A new login ends the earlier session of the same browser, also when it ends with the 403
     page ("As built (ml-y05.35.1.3, PR #158)").
   - Make a new session ([sessions](/features/sessions.md)) and redirect to `/`.
   - Keep only `sub`, `email`, `name`, roles and the `id_token` (for logout).
     Do not keep access or refresh tokens. The app does not call APIs for the user. (The one
     userinfo call is part of the login. The app deletes the access token after it.)
3. `DELETE /auth/logout` (a form with the CSRF token)
   - Delete the session. Close the user's sockets ([sessions](/features/sessions.md)).
   - RP-initiated logout (`logout = "auto"` and discovery has `end_session_endpoint`): redirect to
     `end_session_endpoint` with `id_token_hint` and `post_logout_redirect_uri` =
     `<app base URL>/auth/logged-out` (owner decision 2026-12-09, D7). After the provider
     logout, the provider sends the user to this page.
   - Local logout (else): a 303 redirect to `GET /auth/logged-out` (owner decision 2026-12-09,
     D6, post/redirect/get). Do not redirect to `/auth/login`.
   - The page `/auth/logged-out` tells the user that the mqtt-lens session has ended and that
     the provider session can still be active ([routes](/features/routes.md), "Local logout
     page"). This text is true after both kinds of logout.

## As built (ml-afc.7, PR #105: login flow steps 1 and 2)

`MqttLensWeb.AuthController` has `GET /auth/login` and `GET /auth/callback`.
`MqttLens.Auth.Oidc.exchange_code/4` sends the code and checks the ID token. `GET /login`,
logout and `groups_source = "userinfo"` are not part of this change (for them, see the two
sections below).

| Case | Status | Log event |
|---|---|---|
| Login: the provider is not ready, or `Auth.Flows` is full | 503 | none |
| Callback: a flow cookie (any value) and the provider is not ready. This check is first | 503 | none |
| Callback: no flow cookie, or the flow is unknown, expired or used | 400 | none |
| Callback: no `state` or a wrong `state`, or no `code` | 400 | `login_failed` |
| Callback: error of the token endpoint (also a token response with no ID token) | 400 | `login_failed` |
| Callback: the ID token is refused (signature, `alg`, `iss`, `aud`, `azp`, `exp`, `iat`, `nonce`) | 400 | `login_failed` |
| Callback: the userinfo step fails (`groups_source = "userinfo"`) | 403 page | `login_failed` |
| Callback: no role | 403 page | `login_denied` |
| Callback: `Auth.Sessions` is full | 503 | `login_failed` |

- A 400 or 503 response has a `text/plain` body with only the reason phrase.
- Each callback response deletes the `__Host-mlens-flow` cookie, but not the 503 of the first
  check (ml-s9y): the flow is then not used and the cookie stays, so that a reload can work. A
  flow that the app takes is used up also when a later check fails. A provider that stops after
  the first check gives 503 too.
- The `login_failed` reason is an atom. It has no token, code or claim value.
- `oidcc` gets only the algorithms that are in the discovery document and in {RS256, PS256,
  ES256}. The app always sends the PKCE verifier. It checks `alg`, `iss`, `aud`, `azp`, `exp`,
  `iat` and `nonce` itself too. `config/config.exs` sets the `oidcc` clock skew to 60 s.

## As built (ml-y05.35.1.3, PR #158: the earlier session of the browser)

The earlier session is the session of the token in the session cookie of the callback request.
When the provider answer proves the identity, `callback/2` deletes this session in
`Auth.Sessions` (this closes its sockets) before it makes a new session. The token can be
absent, unknown or expired.

| Callback result | Earlier session | Session cookie |
|---|---|---|
| Login with a role | deleted | new session |
| No role (403 page) | deleted | dropped |
| The userinfo step fails (403 page) | deleted | dropped |
| `Auth.Sessions` is full (503) | deleted | dropped |
| Each case that fails before this point (400, or 503 for a provider that is not ready) | no change | no change |

The sessions of other browsers of the same user do not change. This step writes no `logout`
event.

## As built (ml-afc.8, PR #114: `groups_source = "userinfo"`)

`MqttLens.Auth.Oidc.exchange_code/4` does the userinfo call after the ID token checks. The
access token does not leave this module.

- The app does not use `oidcc_userinfo`. It sends one `GET` with `:httpc`: TLS options of the
  other provider requests, no redirect, no second try, a new connection, and one deadline of
  10 s for the full call.
- The app accepts only status 200, `Content-Type: application/json` (with or without
  parameters), a JSON object and a `sub` that is equal to the ID token `sub`.
- Each other case gives the 403 page, no session and `login_failed`. The reason is one of
  `userinfo_unavailable` (no `userinfo_endpoint` in discovery, or no access token),
  `userinfo_request` (connection error or timeout), `userinfo_status` (also a redirect),
  `userinfo_content_type`, `userinfo_body` and `userinfo_sub`.
- A missing `userinfo_endpoint` does not stop startup. The login fails.
- The app keeps only the `groups_claim` value of the response. It never follows
  `_claim_sources`. A response with no `groups_claim` value gives 403 and `login_denied`.
- No test covers a token response with an ID token and no access token.

## As built (ml-afc.9, PR #111: login flow step 3)

`DELETE /auth/logout` and `GET /auth/logged-out` are in `MqttLensWeb.AuthController`.

- With a valid session, the app deletes it in `Auth.Sessions` (this closes its sockets), logs
  `logout` with `sub`, drops the session cookie and then does RP-initiated or local logout.
- With no valid session, the app drops the session cookie, makes no provider request, and
  redirects to `/login`. It writes no `logout` event.
- All logout redirects have status 303.
- RP-initiated logout sends only `id_token_hint` and `post_logout_redirect_uri` (no
  `client_id`), after the query that `end_session_endpoint` has already.
- With `logout = "auto"`, the app does local logout when the provider is not ready or discovery
  has no `end_session_endpoint`.
- `GET /auth/logged-out` uses the router pipeline `:static_page`: the standard security
  headers, and no session, flash or CSRF token. It reads and writes no cookie.
- The `TopicsLive` page has the logout form. It is a normal HTTP form, not a LiveView event.

## As built (ml-orl.6, PR #197: sending)

Sending is planned ([publish](/features/publish.md)), and a release does not start with
`publish.enabled = true`. With sending off, the login works as before; the only change is
`session_ref` at the end of the `login_success` line.

- `GET /auth/login?send=1` (the exact value `1`), with sending on and
  `require_fresh_login = true`, adds `max_age` = `send_window_minutes` in seconds to the
  authorization request (`Oidc.authorization_url/4`). Each other request has no `max_age`.
- With sending on, the callback puts the permission to send and the send window into the new
  session. With `require_fresh_login = true` it reads `auth_time` from the checked ID token at
  each login ([publish](/features/publish.md), P7.8 and "Send window (as built)"). A missing or
  bad `auth_time` closes the send window; it does not stop the login.
- Known limit: the window can end up to 5 s later than `auth_time` plus the window.

# Reference setup: Keycloak

Keycloak is the reference and test provider. `make integration` uses a demo realm in Docker.
The client settings:

- Confidential client `mqtt-lens`. Standard flow only.
- Off: direct access grants, implicit flow, service account, front-channel logout.
- `pkce.code.challenge.method = S256` (Keycloak rejects requests without PKCE).
- One exact redirect URI: `https://<host>/auth/callback`. Web origin: `https://<host>`. No wildcards.
  Until ml-627.1, the test realm of `make integration` uses `http://localhost:4000/auth/callback`
  (see "Test exception: http://localhost redirect URI").
- `post.logout.redirect.uris`: one exact value, `<app base URL>/auth/logged-out`. For the
  test realm: `http://localhost:4000/auth/logged-out`.
- Client authentication: client secret for the MVP. Later: `private_key_jwt` (oidcc supports it).
- Mapper: `groups` claim in the ID token, full path on.
- An upstream IdP (for example Entra ID) can enforce MFA before Keycloak gets the identity.

As built (ml-afc.10, PR #118): `deploy/keycloak/realm-example.json` has these settings for the
test realm. It also has the user `no-role-user` with no group. All passwords and the client
secret in the file are fake example values.

# Concerns and open questions

1. **Nested claims.** `groups_claim` is a top-level claim name only. A claim in a nested object
   (for example Keycloak `realm_access.roles`) is not supported. Open: is a path syntax necessary
   after the beta?
2. **Local logout page (closed).** ml-6rc.2 added the route `/auth/logged-out`
   ([routes](/features/routes.md)).
3. **Discovery at startup (closed, owner decision 2026-12-09, D3).** See "Discovery at
   startup".
4. **Other providers not tested.** Only Keycloak runs in CI. The provider requirements are the
   contract for other providers. The beta README says "Tested with EMQX and Keycloak".
5. **The http issuer exception is temporary (concern).** `insecure_http_issuer` lets OIDC
   traffic go with no TLS. An operator can set it in production by mistake. The controls are the
   default `false`, the `INSECURE:` warning at each startup and the BETA notice. Follow-up
   ml-627.1 removes the exception before the M8 security review passes. It adds a local CA to the
   Docker Compose file, a Keycloak certificate and a config key for the trusted CA.
6. **Redirect URI and cookie on the local setup (closed for M4, owner decision 2026-12-09).**
   For `make integration`, the app accepts an `http://localhost` or `http://127.0.0.1`
   redirect URI only when `insecure_http_issuer = true` (see "Test exception: http://localhost
   redirect URI"). The `__Host-` cookies stay `Secure`. ml-627.1 removes this exception before
   the M8 security review passes.
   - The beta Compose file (deferred with ml-6rc.3) is not part of this decision. This point
     stays open.
   - (a) The test client and `Secure` cookies over `http://localhost`: closed by the owner
     decision 2026-12-09 (D8). See "Full login test" in [tests](/architecture/testing.md).
   - (b) The source of the redirect URI and the place of the startup check: closed by the
     owner decision 2026-12-09 (D1). See "Redirect URI and post-logout URI of the app".

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Sessions](/features/sessions.md)
3. [Authorization](/features/authorization.md)
4. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
5. [OpenID Connect Discovery 1.0](https://openid.net/specs/openid-connect-discovery-1_0.html)
6. [OpenID Connect RP-Initiated Logout 1.0](https://openid.net/specs/openid-connect-rpinitiated-1_0.html)
