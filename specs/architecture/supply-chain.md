---
type: architecture
title: Supply chain
description: Dependency pinning, CI gates and supply chain controls.
status: draft
tags: [supply-chain, ci]
generated:
  by: claude-opus-5-6
  at: 2026-12-23T17:29:27Z
x-mqttlens-source: docs/DESIGN.md §10
x-mqttlens-beads: [ml-dek, ml-dek.8, ml-40j.3, ml-40j.2]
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
- SBOM (`mix sbom.cyclonedx`). The published image and the published chart are signed with cosign
  (see "Publish workflow").
- Renovate or Dependabot for Hex packages and base images.

## Publish workflow (plan, ml-40j.2)

The method is in [decision 0015](/decisions/0015-deployment-method.md). The names and the chart
values are in [deployment](/architecture/deployment.md), "Image and chart contract".

The workflow does these steps in sequence. A failure stops it.

1. **Start.** Only a push of a tag `vX.Y.Z` or `vX.Y.Z-<pre-release>` starts it. It has no
   `pull_request`, branch or `workflow_dispatch` trigger.
2. **Check before the first push to the registry.** The tag is a correct version. The commit of
   the tag is on `origin/main`. The version is not in GHCR.
3. **Image.** It builds for `linux/amd64` and `linux/arm64`. `scripts/ci/image-check.sh` passes on
   the amd64 image before the push. The image gets only the version tag, and no `latest` tag. It
   has SBOM and provenance attestations.
4. **Image signature.** cosign signs the image digest.
5. **Chart**, after the image job. In a copy of the chart, the workflow sets the version,
   `appVersion` and `image.digest`. It runs `helm lint`, makes the package and pushes it.
6. **Chart signature.** cosign signs the chart digest.

Rules:

- **Keyless signature.** cosign uses the GitHub OIDC identity of the workflow. There is no signing
  key and no extra secret. The certificate names the file `publish.yml` and the tag. A person who
  verifies a signature must check this identity and the issuer. Without this check, a signature
  from a different workflow is also accepted.
- **Permissions.** The default is `contents: read`. Only the jobs that need them have
  `packages: write` and `id-token: write`. The registry login uses `GITHUB_TOKEN`.
- **Pins.** Each action is pinned by a full commit SHA. No untrusted value, for example the tag
  name, is put directly in a `run` step.
- **One publish for each version.** The workflow refuses a version that is in GHCR. If a run
  stops after the image push, do not delete the version and do not move the tag. Run only the
  failed jobs again if that is possible. If it is not possible, publish a new version.
- `image.yml` does not change. It builds on each pull request and pushes nothing.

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
- The rules are checked before the test runs (see "As built").
- Each new Node dependency needs a reason in the PR description, the same as a Hex dependency.

### As built (ml-dek.8, PR #128)

`scripts/ci/e2e.sh` checks `e2e/` before it installs or starts anything.
`scripts/ci/e2e.sh --check-rules DIR` runs only this check on `DIR`. It needs only `jq`. It
fails closed:

- `package.json`, `package-lock.json` and `playwright.config.ts` exist. The two JSON files are
  JSON objects.
- `@playwright/test` is in `package.json`. Each version in `dependencies`, `devDependencies`
  and `optionalDependencies` is exact.
- `package-lock.json` has the same version for each of them.
- Each package in `package-lock.json` has an integrity hash.
- `playwright.config.ts` does not name `firefox` or `webkit`.

The script does not check its own install commands. `test/scripts/e2e_rules_test.exs` (part of
`make check`) checks these points:

- The text of `e2e.sh`: `npm` runs only as `npm ci` with `--ignore-scripts`, no other package
  manager runs, and `playwright install` names only `chromium`.
- The files in `e2e/`: each locked package has an exact version, a sha512 hash and a source on
  `registry.npmjs.org`.
- `e2e.yml`: `pull_request` with no filter, no `pull_request_target` or `workflow_run`,
  `make e2e`, only `permissions: contents: read`, no `secrets`, each action pinned by commit
  SHA, an exact Node version.
- The Makefile: `e2e` runs the script, and `make check` does not run the browser test.

The job uses Node 26.15.1 (`actions/setup-node`). See concern 2.

# Concerns and open questions

1. **Browser download (D4).** `playwright install chromium` downloads a browser build from the
   Playwright download host. The lock file does not pin it; the exact Playwright version
   selects the build. Open: is a cache or a checksum check of the download necessary?
   Proposal: accept for M6, because the job has no secrets and builds no release.
2. **Node version (D4).** As built: the CI job pins Node 26.15.1 with `actions/setup-node`.
   The owner did not confirm this yet.
3. **A tag push starts a publish.** The controls are the "owner only" rule and the check that the
   commit is on `main`. An agent that uses the GitHub login of the owner looks the same as the
   owner to GitHub. See open question 3 of [decision 0015](/decisions/0015-deployment-method.md).
4. **Version in `mix.exs`.** `mix.exs` has its own version. The plan does not compare it with the
   tag. If the two are different, the release in the image has a wrong version. Proposal: the
   release PR sets the version, and a new task adds a check to the workflow.
5. **An OCI tag can move.** The refusal to overwrite is a check in the workflow, not a rule of
   GHCR. A person with write access to the package can replace a version. A replaced version has a
   different digest and no correct signature. Thus the owner verifies before each install.
6. **Checks of the tagged commit.** The workflow checks that the commit is on `main`. It does not
   run `make check` again. The branch protection of `main` is the control. The owner looks at the
   checks of the commit before the tag.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Tests](/architecture/testing.md)
3. [Deployment method](/decisions/0015-deployment-method.md)
4. [Kubernetes deployment](/architecture/deployment.md)
