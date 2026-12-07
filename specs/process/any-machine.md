---
type: process
title: Continue on any machine
description: Setup of a new machine, session start and end, and the rules that let a Claude session on any machine continue the work at any time.
status: draft
tags: [process, setup, session, beads, git]
generated:
  by: claude-opus-5-5
  at: 2026-12-07T17:00:00Z
x-mqttlens-beads: [ml-1a7.13]
---

# Continue on any machine

This page is an instruction set, not a status report. Do not write status here.
The current state comes only from beads, git and `gh`. Never take the state from chat history,
from memory files or from notes on one machine.

Do the steps in sequence. Each step names the page that has the full rule.

## 1. One-time setup of a new machine

Do these steps once for each machine.

1. Install the tools.
   - Erlang and Elixir: the versions in `.tool-versions` (`erlang 28.5.0.8`, `elixir 1.20.5-otp-28`). Use asdf or mise. See [toolchain versions](/decisions/0009-toolchain-versions.md).
   - `bd` 1.3.4 and `dolt` 2.7.6. Use these pinned versions only. Check the checksums as [beads setup](/process/beads.md) tells.
   - `gh`, authenticated to the owner's personal GitHub account (`gh auth status`).
   - Docker. `make integration` needs it.
2. Clone the code repo and go into it.
   ```
   git clone https://github.com/BillyGrande/mqtt-lens.git
   cd mqtt-lens
   ```
3. Set the git hooks path. Use the relative path:
   ```
   git config core.hooksPath .githooks
   ```
   Do not use an absolute path. An absolute path is correct on one machine only.
4. Set the repo-local git identity: user name `BillyGrande` and the GitHub noreply address. The pre-commit hook refuses other identities ([guardrails](/process/guardrails.md)).
5. Get the deny-list. The owner copies it by hand to `~/.config/mqtt-lens/denylist`, or sets `MQTTLENS_DENYLIST` to its path. The deny-list is private. It is not in git and not in beads. Never put it in a commit, an issue or a message. Without it, the pre-commit and pre-push hooks fail closed. This is correct. Do not bypass them.
6. Get the beads database (server mode, database `ml`). The remote is the private work repo in `sync.remote` of `.beads/config.yaml`.
   ```
   bd bootstrap
   bd dolt pull
   bd metrics off
   ```
   **Never run `bd init` in this repo.** `bd init` writes many files and sets `core.hooksPath=.beads/hooks`, which removes our git hooks ([beads setup](/process/beads.md)). Use `bd bootstrap` for a new clone.
   `bd metrics off` is once for each machine. `DO_NOT_TRACK=1` and `DOLT_DISABLE_EVENT_FLUSH=1` come from `.claude/settings.json`. You do not set them by hand.
7. Build and check.
   ```
   make setup
   bash scripts/test-hooks.sh
   make check
   ```
   `scripts/test-hooks.sh` must pass. `make check` must end with `0 failures` and no warnings. If a step fails, stop and tell the owner. Do not change a test or a hook to make it pass.

## 2. Start of each session

Do these steps at the start of each session, also after `/clear` and after a switch from another machine.

1. Make sure that this machine is the only active machine ([one active machine](#one-active-machine)).
2. Update the main checkout. It must be on `main` and clean.
   ```
   git checkout main
   git fetch origin
   git pull --ff-only
   bd dolt pull
   bd prime
   ```
   If `git pull --ff-only` fails, stop and tell the owner. Do not merge and do not reset.
3. Do the session-start steps in [the orchestrator](/process/orchestrator.md#session-start-any-time-also-after-clear).
4. Find the stage of each task that is in progress ([find the current state](#3-find-the-current-state)).
5. Dispatch the next role as [the overview](/process/overview.md) and [the orchestrator dispatch rules](/process/orchestrator.md#dispatch-rules-performance-without-spaghetti) tell.

## 3. Find the current state

Use only these sources:

| Question | Source |
|---|---|
| What is open, ready or blocked? | `bd list --status in_progress`, `bd ready --json`, `bd list --label needs-human` |
| What did each role do on a task? | `bd show <id> --json` and `bd comments <id> --json`: labels and RESULT comments |
| Which PRs are open, and do their checks pass? | `gh pr list`, `gh pr checks <n>`, `gh pr view <n> --json headRefOid` |
| Which branches exist? | `git branch -r --list 'origin/task/*'`, `git log origin/main..origin/task/<id>` |

### Stage of a task that is in progress

Ask these questions in sequence. The first "no" gives the next role.

1. Is there a commit with a `Tests-Committed:` trailer on `origin/task/<id>`?
   (`git log origin/main..origin/task/<id> --grep='^Tests-Committed:'`). No → test-author.
2. Is a PR open for `task/<id>`? (`gh pr list --head task/<id>`). No → implementer.
3. Is there a verifier RESULT comment with `RESULT: pass` for the current PR head? No → verifier.
4. Is there a reviewer RESULT comment for the current PR head, with no open `important` finding? No → reviewer.
5. Has the task the label `security`, and is there no security-reviewer RESULT comment for the current PR head? → security-reviewer.
6. All yes → the PR waits for the owner's word to merge ([merge](/process/orchestrator.md#merge-h3)).
7. After the merge → spec-keeper, then the orchestrator closes the task.

A RESULT comment counts only for the PR head commit that it names. If the PR has new commits, run that role again.
A `RESULT: fail` means that the previous role must fix the problem first. Two failed attempts on one task → label `needs-human`.

### Claims from another machine

A task can have a claim from an agent on another machine. That agent does not run on this machine.

- Look at the claim and its lease in `bd show <id> --json`.
- If the lease is expired, the claim is stale. Release it with `bd unclaim <id> --force` before you dispatch the next role.
- If the lease is not expired, do not release it. Find out first if the other machine is still active. If you do not know, ask the owner.

## 4. End of each session

Do these steps at the end of each session, and always before a switch to another machine.

1. Every agent is finished or stopped. Each finished agent has its RESULT comment in beads.
2. Every task branch is pushed: `git push origin task/<id>`. Work that is only in a local worktree is lost to the other machine.
3. Push beads:
   ```
   bd dolt push
   ```
   The pre-push scan runs on the beads export. If it fails, stop and tell the owner. Do not bypass it.
4. The main checkout is on `main` and clean.
5. Stop work on this machine before you start on the other machine.

## Rules

### One active machine

Only one machine is active at a time. If two machines write to beads at the same time, Dolt gets conflicts.
The switch is always: end of session on machine A (section 4), then start of session on machine B (section 2).

### Branch rules

- Each task has one branch `task/<id>`. Make it from `origin/main`.
- **Never stack a branch on another task branch.** Do not make a child branch for each child task from its parent's branch. Each child task gets its own branch from `origin/main` and its own PR.
- **Never merge `main` into a task branch.** The test-tamper check refuses a merge commit. Use rebase only.
- Force push is blocked. A broken branch, or a branch that cannot rebase, gets a replacement branch `task/<id>-r2`. Make it from `origin/main`, cherry-pick the commits, open a new PR, and close the old PR with a note that names the new PR ([dispatch rules](/process/orchestrator.md#dispatch-rules-performance-without-spaghetti)).
- A fix that a review finds on an open PR goes on that PR's branch. The orchestrator writes `Branch: task/<id>` in a dispatch comment on the fix task.
- One task = one branch = one PR ([overview principle 7](/process/overview.md)).

### Who writes what

- Only the main session writes `.claude/**` (hooks, agents, settings). `guard.sh` blocks role agents. Exception: the test-author can write `.claude/hooks/test/**`. See [roles](/process/roles.md).
- The architect and the spec-keeper write in the main checkout. Never run two main-checkout writers at the same time. After each of them, switch the main checkout back to `main`.
- Other role agents work in their own worktrees ([roles](/process/roles.md)).

### Merge

Merge only on the owner's word for that PR or batch, with `gh pr merge <n> --rebase`. Role agents never merge ([0012](/decisions/0012-merge-on-owner-word.md)).

## Concerns and open questions

- Concern: the first machine has an absolute `core.hooksPath`. Step 3 of section 1 uses the relative path `.githooks`. The owner can change the first machine to the relative path too.
- Open question: the lease length of a claim is the `bd` default. A session on machine B can see a live lease from machine A for some time after machine A stops. Section 3 tells the session to ask the owner in that case. Should the end of session (section 4) also release the claims of stopped agents?
- Open question: the deny-list copy is by hand. There is no check that the two machines have the same deny-list version.

# Citations

1. [The orchestrator](/process/orchestrator.md)
2. [Development process overview](/process/overview.md)
3. [Roles](/process/roles.md)
4. [beads issue database](/process/beads.md)
5. [Guardrails](/process/guardrails.md)
6. [Merge on the owner's word](/decisions/0012-merge-on-owner-word.md)
7. [Toolchain versions](/decisions/0009-toolchain-versions.md)
