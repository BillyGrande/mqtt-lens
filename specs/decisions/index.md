# Decisions

- [Elixir and Phoenix LiveView](/decisions/0001-elixir-phoenix-liveview.md): The application uses Elixir and Phoenix LiveView. It replaced the v1 Rust and TypeScript design.
- [WebSocket, not SSE](/decisions/0002-websocket-not-sse.md): Live updates use the LiveView WebSocket.
- [No Trusted Types](/decisions/0003-no-trusted-types.md): The CSP does not use trusted-types none.
- [emqtt without QUIC](/decisions/0004-emqtt-without-quic.md): The MQTT client is emqtt built without QUIC, with a quicer override.
- [No IP allow-list](/decisions/0005-no-ip-allow-list.md): The app is public from the first deployment with no IP allow-list.
- [Public repository and personal accounts](/decisions/0006-public-repo.md): The repository is public on the personal GitHub account, with GHCR, Apache-2.0 and a noreply git identity.
- [beads, OKF and orchestrator process](/decisions/0007-beads-okf-orchestrator-process.md): Agents work through beads issues, OKF specs and an orchestrator that never writes code.
- [beads server mode and private remote](/decisions/0008-beads-server-mode-private-remote.md): beads runs in server mode with telemetry off, and syncs to a separate private repository.
- [Toolchain versions](/decisions/0009-toolchain-versions.md): The toolchain versions come from Spike S0.
- [OIDC provider is a deployment value](/decisions/0010-oidc-provider-deployment-value.md): The OIDC provider, its issuer, client, group claim and groups are deployment values. Keycloak is the reference provider.
- [Reference broker EMQX 6.2.2](/decisions/0011-reference-broker-emqx.md): EMQX 6.2.2 is the reference and test broker. It is not a requirement.
- [Merge on the owner's word](/decisions/0012-merge-on-owner-word.md): The main session or the orchestrator runs the rebase merge only on the owner's word for each PR or batch. Role agents never merge.
- [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md): The app needs only standard MQTT and standard OIDC. EMQX and Keycloak stay the reference and test setup. The role format is ready for publish after the beta.
- [Anonymous broker access as an explicit opt-in](/decisions/0014-anonymous-broker-opt-in.md): The key anonymous = true in [broker] lets the app connect with no username and no password. It is an exception to the subscribe-only broker user rule of decision 0013. The default stays fail closed.
- [Deployment method](/decisions/0015-deployment-method.md): The owner pushes a tag, a workflow publishes the signed image and the OCI Helm chart, and the owner installs the chart with helm by hand. The cluster pulls the image by digest.
- [Sending payloads as an explicit opt-in](/decisions/0016-publish-opt-in.md): PLANNED, not in the code. Users with a publish role can send payloads, also with an anonymous broker (option A). The default is no sending. A second broker user with a narrow ACL (option B) stays the recommended control.
