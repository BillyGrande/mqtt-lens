---
type: architecture
title: Supply chain
description: Dependency pinning, CI gates and supply chain controls.
status: draft
tags: [supply-chain, ci]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-29T11:18:11Z
x-mqttlens-source: docs/DESIGN.md §10
x-mqttlens-beads: [ml-dek, ml-dek.8, ml-40j.3, ml-40j.2, ml-40j.7, ml-40j.8, ml-40j.10, ml-y05.35.3.1, ml-40j.16, ml-40j.5, ml-40j.17, ml-y05.35.4.9, ml-40j.19, ml-orl.3, ml-orl.16]
---

# Supply chain

- `mix.lock` committed. Erlang and Elixir versions pinned in `.tool-versions`.
- Builder and runtime images pinned by digest.
- Tailwind and esbuild versions pinned in `config/config.exs`. CI checks their SHA-256 sums.
- Git dependencies (`heroicons`) pinned by commit SHA. No daisyUI.
- CI fails if `_build` contains any native library (`*.so`): the release is NIF-free.
- Dependencies with no release in 18 months need a decision in `specs/decisions/`
  (S0 found `telemetry_metrics_prometheus_core`; the app does not use it. Close to the limit:
  `logger_json`, `mix_audit`).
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

## Publish workflow (as built, ml-40j.2, PR #132)

The method is in [decision 0015](/decisions/0015-deployment-method.md). The names and the chart
values are in [deployment](/architecture/deployment.md), "Image and chart contract".

The workflow is `.github/workflows/publish.yml`. It has two jobs, `image` and `chart`. It does
these steps in sequence. A failure stops it. The first run, for the tag
`v0.1.0-rc.1`, ended with success on 2026-12-23.

1. **Start.** Only a push of a tag that matches `vX.Y.Z` or `vX.Y.Z-*` starts it. It has no
   `pull_request`, branch or `workflow_dispatch` trigger. One run for each tag at a time.
2. **Check of the tag.** The tag is a correct version (semver with no build metadata). The commit
   of the tag is on `origin/main`. The `X.Y.Z` of the tag is equal to the version in
   `mix.exs` (as built, ml-40j.5, PR #159). A pre-release tag has the version of its release in
   `mix.exs`, so only `X.Y.Z` is compared. `mix.exs` must have exactly one line
   `version: "X.Y.Z",`.
3. **Build and check.** It builds `linux/amd64` and loads it. `scripts/ci/image-check.sh` must
   pass on this image (also the check of the emqtt patch, see "Patch of emqtt").
4. **Check of GHCR.** The image version and the chart version are not in GHCR. Only the answer
   "not found" or "manifest unknown" means that a version is free. Each other answer stops it.
5. **Image.** It builds `linux/amd64` and `linux/arm64` and pushes them, with no build cache of
   other runs. The image gets only the version tag, and no `latest` tag. It has SBOM and
   provenance (`mode=max`) attestations.
6. **Image signature.** cosign signs the image digest.
7. **Chart job**, after the image job. It checks again that the chart version is not in GHCR.
   Then `scripts/ci/publish-chart.sh VERSION IMAGE_DIGEST` changes a copy of the chart (version,
   `appVersion`, `image.digest`), runs `helm lint`, makes the package and pushes it. The
   examples in `ci/` are not in the package.
8. **Chart signature.** cosign signs the chart digest.

`publish-chart.sh --dry-run` does all steps but the push. `--out DIR` keeps the package.
`test/scripts/publish_workflow_test.exs` (part of `make check`) runs the steps in a simulator
with no push.

Rules:

- **Keyless signature.** cosign uses the GitHub OIDC identity of the workflow. There is no signing
  key and no extra secret. The certificate names the file `publish.yml` and the tag. A person who
  verifies a signature must check this identity and the issuer. Without this check, a signature
  from a different workflow is also accepted.
- **Permissions.** The default is `contents: read`. Only the jobs that need them have
  `packages: write` and `id-token: write`. The registry login uses `GITHUB_TOKEN`.
- **Pins.** Each action is pinned by a full commit SHA. No untrusted value, for example the tag
  name, is put directly in a `run` step.
- **Images of the publish job** (as built, ml-40j.8, PR #138). The actions of the `image` job
  start images, and this job can sign. The QEMU image (`binfmt`), the BuildKit image and the
  SBOM generator (`buildkit-syft-scanner`) are pinned by digest. QEMU has `cache-image: false`,
  so its image does not come from the Actions cache. To update an image, change the digest in
  `publish.yml` and in the test. The pinned images ran the first time on the tag
  `v0.1.0-rc.1`.
- **Verify, then install.** A signature alone does not show that the commit was reviewed. Thus
  the owner also checks that the commit of the tag is on `main`, and gives that commit to
  `cosign verify` with `--certificate-github-workflow-sha`. The owner pulls the chart, verifies
  it and the image, and installs the local `.tgz` file that was verified
  ([deployment](/architecture/deployment.md), "First deployment (owner steps)"). The chart
  README has the same steps.
- **One publish for each version.** The workflow refuses a version that is in GHCR. Do not move
  the tag. If the chart job fails, run only the failed jobs again. If the image job fails after
  its push, a new run of that job refuses the version. The header of `publish.yml` then permits
  two ways: delete that version in GHCR, or use a new version. Prefer a new version.
- `image.yml` does not change. It builds on each pull request and pushes nothing.

## Check of the release image (as built, ml-orl.3, PR #195)

`scripts/ci/image-check.sh` also checks that sending is off. **A release does not start with
`publish.enabled = true`** ([publish](/features/publish.md), P2.7). `image.yml` and
`publish.yml` call the script, so neither workflow changed.

- The check runs when the image has `/app/lib/mqtt_lens-*`.
- It starts the image with its usual entrypoint and command, a complete config with
  `publish.enabled = true`, fake secrets and no network. The limit is 60 s.
- It passes only if the container stops with a status that is not 0 and the output has the
  text `publish.enabled = true is not available`. Another reason, status 0 or the time limit
  makes the script fail.
- The test is `test/mqtt_lens/image/image_publish_stop_test.exs` (tag `docker`).

## Patch of emqtt (as built, ml-y05.35.3.1, PR #148)

`patches/emqtt_frame.patch` changes `emqtt_frame` of emqtt 1.16.2: the MQTT 5 user properties
of a packet parse in linear time and keep the order of the packet. emqtt has the license
Apache-2.0, and the change has the same license. emqtt stays a Hex dependency with its
checksums in `mix.lock`, so the dependency audits check it.

How the build applies it:

- `mix deps.get` is an alias in `mix.exs`. After the fetch it runs `scripts/ci/patch-deps.sh`.
  Each build path starts with `mix deps.get`.
- The script applies the patch to `deps/emqtt` with no fuzz. It removes each
  `_build/<env>/lib/emqtt` that has the module from before the patch, so mix compiles emqtt
  again. A second run changes nothing. It fails closed: a missing or empty patch file, a
  missing source, a missing `patch` command or a patch that does not apply stops the build.
- The `Dockerfile` installs `patch` and copies the patch file and the script before
  `mix deps.get`.
- `scripts/ci/image-check.sh` fails for a release image that has no `emqtt_frame` module or has
  the module without the patch.
- An existing clone must run `make setup` one time
  ([any machine](/process/any-machine.md)).
- `mix deps.update` does not run the alias. Run `mix deps.get` after it.

When emqtt gets a new version:

1. If the patch does not apply, `mix deps.get` fails. Do not skip the script.
2. Look at the source of the new version. If it has the same change, remove the patch, the
   script, the alias, the `Dockerfile` lines, the image check and their tests in one reviewed
   task.
3. If it does not, make the patch again for the new source. The tests of the parser and of the
   patch script must pass.

## Hex and Rebar3 of the image build (as built, ml-y05.35.4.9)

- The `Dockerfile` installs Hex 2.8.0 (`mix archive.install`) and Rebar3 3.28.0
  (`mix local.rebar`) from fixed URLs on `builds.hex.pm`, each with a SHA-512. A file with a
  different sum stops the build.
- The sums are the lines of `builds.hex.pm/installs/hex.csv` and `rebar.csv` for these URLs.
- To update: set the new URL and sum, and compare the sum of the downloaded file with the CSV
  line. Check the versions again when Elixir or OTP of the builder changes.
- The Debian packages of the builder have no fixed version (accepted): the base images are
  pinned by digest, and security updates must come in.
- These rules apply to the image only. The CI workflows install Hex and Rebar with
  `erlef/setup-beam`, with no fixed version. Open: must CI pin them too?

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
3. **A tag push starts a publish.** The controls are the "owner only" rule, the check that the
   commit is on `main`, and the owner's verify steps before an install. An agent that uses the GitHub login of the owner looks the same as the
   owner to GitHub. See open question 3 of [decision 0015](/decisions/0015-deployment-method.md).
4. **Version in `mix.exs` (closed, as built, ml-40j.5, PR #159).** The workflow compares the
   `X.Y.Z` of the tag with `mix.exs` (step 2 of "Publish workflow").
5. **An OCI tag can move.** The refusal to overwrite is a check in the workflow, not a rule of
   GHCR. A person with write access to the package can replace a version. A replaced version has a
   different digest and no correct signature. Thus the owner verifies before each install.
6. **Checks of the tagged commit.** The workflow checks that the commit is on `main`. It does not
   run `make check` again. The branch protection of `main` is the control. The owner looks at the
   checks of the commit before the tag.
7. **First publish (closed).** The publish of `v0.1.0-rc.1` ended with success, so the check of
   step 4 does not stop a first release.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Tests](/architecture/testing.md)
3. [Deployment method](/decisions/0015-deployment-method.md)
4. [Kubernetes deployment](/architecture/deployment.md)
