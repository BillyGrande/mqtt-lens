---
type: feature
title: OIDC login
description: Provider requirements, OIDC config values and the Authorization Code + PKCE login flow for any OIDC provider.
status: draft
tags: [auth, oidc, security]
generated:
  by: claude-opus-5-5
  at: 2026-12-08T09:00:00Z
x-mqttlens-source: docs/DESIGN.md §4.1-4.2
x-mqttlens-beads: [ml-6rc.1]
---

# OIDC login

The app works with each OpenID Connect provider that meets the provider requirements below.
The app has no provider-specific code. Keycloak is the reference and test provider
([decision 0013](/decisions/0013-broker-and-provider-agnostic.md)).

# Provider requirements

The provider must:

1. Publish an OpenID Provider Configuration document at `<issuer>/.well-known/openid-configuration`
   over `https://`. The app gets all endpoints from this document (discovery). The app has no
   hard-coded endpoint path.
2. Put an `issuer` value in the discovery document that is equal to the configured `issuer`
   (exact string match). If it is not equal, startup fails (fail closed, T13 mix-up).
3. Support the Authorization Code flow with PKCE `S256`.
4. Support a confidential client with `client_secret_basic` or `client_secret_post`.
5. Sign ID tokens with RS256, PS256 or ES256, and publish the keys at `jwks_uri`.
6. Accept one exact redirect URI: `https://<host>/auth/callback`. No wildcards.
7. Send the group claim (see `groups_claim`) in the ID token or in the userinfo response.

The provider can also:

- Publish `end_session_endpoint`. Then logout is RP-initiated logout. If not, logout is local only.
- Publish `userinfo_endpoint`. This is necessary only when `groups_source = "userinfo"`.

The provider (or the IdP behind it) enforces MFA. The app does not.

# Config values

All values are in the `[oidc]` table of the mounted config file. They are deployment values.
They are not in this repository ([decision 0010](/decisions/0010-oidc-provider-deployment-value.md)).
An unknown key stops startup (fail closed).

| Key | Default | Rule |
|---|---|---|
| `issuer` | (required) | `https://` URL. An `http://` issuer stops startup. |
| `client_id` | (required) | The ID token `aud` must contain this value. `azp`, when present, must be equal to it. |
| `client_secret_file` | (required) | Path of the mounted secret file. The secret is not in the config file. |
| `scopes` | `["openid"]` | `openid` must be in the list. Some providers need one more scope to send the group claim (for example `groups` or `profile`). |
| `groups_claim` | `"groups"` | Name of the top-level claim that holds the groups. Any string, also a namespaced claim name such as `https://example.org/groups`. |
| `groups_source` | `"id_token"` | `"id_token"` or `"userinfo"`. The place where the app reads `groups_claim`. |
| `logout` | `"auto"` | `"auto"`: RP-initiated logout if discovery has `end_session_endpoint`, else local logout. `"local"`: always local logout. |

## Group claim values

- The claim value must be a list of strings, or one string. One string is a list with one item.
- Any other value (a number, a map, a list with a non-string item) gives no groups. The result
  is no role, then a 403 page (fail closed).
- If the claim is missing, the user has no groups. The result is a 403 page.
- The app compares group values with the `groups` of each role: exact, byte-for-byte and
  case-sensitive ([authorization](/features/authorization.md)). The app does not change the
  values. Thus the role config must use the same format as the provider. Examples:
  - Keycloak with "full group path" on: `/mqtt-lens/dev`.
  - Entra ID: group object IDs (GUIDs), for example `00000000-0000-0000-0000-000000000001`.
  - Other providers: plain group names, for example `mqtt-lens-dev`.

## Known limit: Entra ID group overage

When an Entra ID user is in too many groups, Entra ID does not put the `groups` claim in the
token. It puts an overage reference (`_claim_names`, `_claim_sources`) in its place. The app
does not follow this reference and does not call Microsoft Graph. Thus this user has no groups
and gets a 403 page (fail closed).

Ways to prevent this (deployment choice):

- In Entra ID, send only the groups that are assigned to the application.
- Use Entra ID app roles and set `groups_claim = "roles"`.

# Login flow

1. `GET /auth/login`
   - Make `state` (256 bit), `nonce` (256 bit), and a PKCE verifier with `:crypto.strong_rand_bytes/1`.
   - Keep them in `Auth.Flows` (ETS, TTL 5 min, max 10 000 entries; when full, return 503).
   - Set cookie `__Host-mlens-flow` = flow ID (HttpOnly, Secure, SameSite=Lax, Max-Age=300).
   - Redirect to the `authorization_endpoint` from discovery with `response_type=code`,
     `scope` = the configured `scopes`, and `code_challenge_method=S256`.
2. `GET /auth/callback?code&state`
   - Get the flow by cookie, then delete it (one use only).
   - Compare `state` with `Plug.Crypto.secure_compare/2`. If it does not match, return 400 and log `login_failed`.
   - Exchange the code at the `token_endpoint` with `oidcc` (back channel, TLS with certificate checks, 10 s timeout).
   - Check the ID token:
     - signature with JWKS (cached by the oidcc provider worker; refreshed on an unknown `kid`, max 1 refresh per minute)
     - `alg` in {RS256, PS256, ES256}; never `none`, never HS*
     - `iss` = the configured issuer (exact match)
     - `aud` contains `client_id`; `azp` = `client_id` when present
     - `exp`, `iat` with max 60 s clock skew
     - `nonce` = the flow nonce
   - Get the groups:
     - `groups_source = "id_token"`: read `groups_claim` from the checked ID token.
     - `groups_source = "userinfo"`: call `userinfo_endpoint` one time with the access token
       (back channel, TLS with certificate checks, 10 s timeout). The userinfo `sub` must be
       equal to the ID token `sub`. If not, or if the call fails, return the 403 page and log
       `login_failed`. Read `groups_claim` from the userinfo response.
   - Map the groups to roles ([authorization](/features/authorization.md)). **No role → 403 page, no session.**
   - Make a new session ([sessions](/features/sessions.md)) and redirect to `/`.
   - Keep only `sub`, `email`, `name`, roles and the `id_token` (for logout).
     Do not keep access or refresh tokens. The app does not call APIs for the user. (The one
     userinfo call is part of the login. The app deletes the access token after it.)
3. `DELETE /auth/logout` (a form with the CSRF token)
   - Delete the session. Close the user's sockets ([sessions](/features/sessions.md)).
   - RP-initiated logout (`logout = "auto"` and discovery has `end_session_endpoint`): redirect to
     `end_session_endpoint` with `id_token_hint` and `post_logout_redirect_uri`.
   - Local logout (else): show a page that tells the user that the mqtt-lens session has ended
     and that the provider session can still be active. Do not redirect to `/auth/login`.

# Reference setup: Keycloak

Keycloak is the reference and test provider. `make integration` uses a demo realm in Docker.
The client settings:

- Confidential client `mqtt-lens`. Standard flow only.
- Off: direct access grants, implicit flow, service account, front-channel logout.
- `pkce.code.challenge.method = S256` (Keycloak rejects requests without PKCE).
- One exact redirect URI: `https://<host>/auth/callback`. Web origin: `https://<host>`. No wildcards.
- Client authentication: client secret for the MVP. Later: `private_key_jwt` (oidcc supports it).
- Mapper: `groups` claim in the ID token, full path on.
- An upstream IdP (for example Entra ID) can enforce MFA before Keycloak gets the identity.

# Concerns and open questions

1. **Nested claims.** `groups_claim` is a top-level claim name only. A claim in a nested object
   (for example Keycloak `realm_access.roles`) is not supported. Open: is a path syntax necessary
   after the beta?
2. **Local logout page.** The local logout page needs a route. [Routes](/features/routes.md) is
   not changed by ml-6rc.1. Follow-up task ml-6rc.2 adds it.
3. **Discovery at startup.** If the discovery document cannot be read at startup, the app cannot
   check rule 2. Proposal: `/readyz` is not ready until discovery succeeds and the issuer check
   passes. Owner decision is necessary.
4. **Other providers not tested.** Only Keycloak runs in CI. The provider requirements are the
   contract for other providers. The beta README says "Tested with EMQX and Keycloak".

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Sessions](/features/sessions.md)
3. [Authorization](/features/authorization.md)
4. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
5. [OpenID Connect Discovery 1.0](https://openid.net/specs/openid-connect-discovery-1_0.html)
6. [OpenID Connect RP-Initiated Logout 1.0](https://openid.net/specs/openid-connect-rpinitiated-1_0.html)
