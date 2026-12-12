---
type: architecture
title: Supply chain
description: Dependency pinning, CI gates and supply chain controls.
status: draft
tags: [supply-chain, ci]
generated:
  by: claude-opus-5-5
  at: 2026-12-12T16:00:00Z
x-mqttlens-source: docs/DESIGN.md §10
x-mqttlens-beads: [ml-dek, ml-dek.8]
---

# Supply chain

- `mix.lock` committed. Erlang and Elixir versions pinned in `.tool-versions`.
- Builder and runtime images pinned by digest.
- Tailwind and esbuild versions pinned in `config/config.exs`. CI checks their SHA-256 sums.
- Git dependencies (`heroicons`) pinned by commit SHA. No daisyUI.
- CI fails if `_build` contains any native library (`*.so`): the release is NIF-free.
- Dependencies with no release in 18 months need a decision in `specs/decisions/`
  (at S0: `telemetry_metrics_prometheus_core`; close to the limit: `logger_json`, `mix_audit`).
- CI gates (all must pass):
  - `mix compile --warnings-as-errors` (this includes the 1.20 type-checker warnings)
  - `mix format --check-formatted`
  - `mix credo --strict` (with the `UnsafeToAtom` and `raw/1` checks)
  - `mix sobelow --exit --threshold low` (Phoenix security scan)
  - `mix deps.audit` (`mix_audit`, known CVEs) and `mix hex.audit` (retired packages)
  - `mix deps.unlock --check-unused`
  - `mix test` (with coverage of `Authz`, `Auth` and `Display` at 100%)
- Minimal dependencies. Each new dependency needs a reason in the PR description.
- SBOM (`mix sbom.cyclonedx`). Image signing with cosign (stage 2).
- Renovate or Dependabot for Hex packages and base images.

## Browser test dependencies (owner decision 2026-12-12, D4, ml-dek.8)

The Playwright browser test of M6 ([tests](/architecture/testing.md), "Browser test") adds a
Node dev dependency tree and a browser download to CI. These rules limit the risk:

- The Node files are only in `e2e/` (`package.json`, `package-lock.json`). The app, the assets
  build and the release do not use them. The release image has no Node and no Playwright.
- The Playwright version is exact: `package.json` has no range (no `^`, no `~`), and
  `package-lock.json` is committed with the integrity hashes.
- Install only with `npm ci --ignore-scripts`. No `npm install` in CI. No install scripts of a
  package run.
- Install only Chromium (`playwright install chromium`). No other browser.
- The test runs in a separate CI job. This job gets no secrets: no release, deploy, signing or
  registry secrets, and no tokens other than the default read-only `GITHUB_TOKEN`. The job has
  `permissions: contents: read`.
- `scripts/ci/e2e.sh` checks these rules before the test runs: the exact version, the
  `--ignore-scripts` flag and Chromium only.
- Each new Node dependency needs a reason in the PR description, the same as a Hex dependency.

# Concerns and open questions

1. **Browser download (D4).** `playwright install chromium` downloads a browser build from the
   Playwright download host. The lock file does not pin it; the exact Playwright version
   selects the build. Open: is a cache or a checksum check of the download necessary?
   Proposal: accept for M6, because the job has no secrets and builds no release.
2. **Node version (D4).** No rule pins the Node version of the CI job yet. Proposal: pin it in
   the job (for example with `actions/setup-node` and an exact version). The owner confirms.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Tests](/architecture/testing.md)
