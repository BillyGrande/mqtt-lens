# Features

- [Authorization](/features/authorization.md): Role model, server-side checks and the LiveView event rule.
- [Broker ingest](/features/broker-ingest.md): Broker-neutral MQTT connection, the subscribe-only broker user, and subscriptions.
- [OIDC login](/features/oidc-login.md): Provider requirements, OIDC config values and the Authorization Code + PKCE login flow for any OIDC provider.
- [Send payloads (publish)](/features/publish.md): PLANNED, a user cannot send yet; the role permission, the [publish] table with its startup checks, the session values, the send connection, the audit writer and the one send function with its limits are built, the page is not. Rules for sending a payload to an MQTT topic: opt-in, role permission, second connection, confirmation, limits, audit and loss of access.
- [Routes and LiveViews](/features/routes.md): Route table, authentication per route, and the live_session rule.
- [Sessions and socket lifetime](/features/sessions.md): Server-side sessions, cookie settings, timeouts and socket lifetime.
- [Web security](/features/web-security.md): Response headers, rendering of untrusted content, cross-site protection, request limits and errors.
