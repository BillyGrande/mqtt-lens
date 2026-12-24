---
type: process
title: Continue on any machine
description: Setup of a new machine, session start and end, and the rules that let a Claude session on any machine continue the work at any time.
status: draft
tags: [process, setup, session, beads, git]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-24T02:45:00Z
x-mqttlens-beads: [ml-1a7.13, ml-y05.35.3.1, ml-40j.16]
---

# Continue on any machine

This page is an instruction set, not a status report. Do not write status here.
The current state comes only from beads, git and `gh`. Never take the state from chat history,
from memory files or from notes on one machine.

Do the steps in sequence. Each step names the page that has the full rule.

## Who runs which step

Each step on this page has one of these runners:

| Runner | How | Can run |
|---|---|---|
| **Owner shell** | A terminal outside Claude, or a command with the `!` prefix in the Claude session. A `!` command is not a tool call, so the Claude hooks should not check it (not tested). | All commands on this page. |
| **Main session** | `claude` with no `--agent`. | The commands that `guard.sh` and `bash-policy.sh` allow for a session with no agent type. Only this session may start the Claude CLI; `bash-policy.sh` blocks it for every role agent ([guardrails](/process/guardrails.md#claude-cli-block-as-built)). |
| **Orchestrator** | `claude --agent orchestrator` ([enforcement](/process/orchestrator.md#enforcement)). | Only `bd *`, `git status`, `git log`, `git worktree list`, `git worktree remove`, `gh pr view`, `gh pr list`, `gh pr checks` and `gh pr merge <n> --rebase`. No `;`, `&`, `|`, `$`, `<`, `>` or backticks. |

The orchestrator cannot run `git fetch`, `git pull`, `git checkout` or `git push`. The owner shell runs them.

## 1. One-time setup of a new machine

Runner: owner shell. Do these steps once for each machine.

1. Install the tools.
   - Erlang and Elixir: the versions in `.tool-versions` (`erlang 28.5.0.8`, `elixir 1.20.5-otp-28`). Use asdf or mise. See [toolchain versions](/decisions/0009-toolchain-versions.md).
   - `bd` 1.3.4 and `dolt` 2.7.6. Use these pinned versions only. Check the checksums as [beads setup](/process/beads.md) tells.
   - `gh`, authenticated to the owner's personal GitHub account (`gh auth status`).
   - `jq` and `realpath` (GNU coreutils). All `.claude/hooks/*.sh` and `scripts/test-hooks.sh` need them.
   - Docker. `make integration` needs it.
   - Claude Code.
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
4. Set the repo-local git identity. The pre-commit hook refuses other identities (`.githooks/lib.sh`, [guardrails](/process/guardrails.md)).
   ```
   git config user.name BillyGrande
   git config user.email 23191012+BillyGrande@users.noreply.github.com
   ```
5. Get the deny-list. The owner copies it by hand to `~/.config/mqtt-lens/denylist`, or sets `MQTTLENS_DENYLIST` to its path. The deny-list is private. It is not in git and not in beads. Never put it in a commit, an issue or a message. Without it, the pre-commit and pre-push hooks fail closed. This is correct. Do not bypass them.
6. Get the beads database (server mode, database `ml`). The remote is the private work repo in `sync.remote` of `.beads/config.yaml`.
   ```
   bd bootstrap
   bd dolt pull
   bd metrics off
   ```
   **Never run `bd init` in this repo.** `bd init` writes many files and sets `core.hooksPath=.beads/hooks`, which removes our git hooks ([beads setup](/process/beads.md)). Use `bd bootstrap` for a new clone.
   `bd metrics off` is once for each machine. In a Claude session, `DO_NOT_TRACK=1` and `DOLT_DISABLE_EVENT_FLUSH=1` come from `.claude/settings.json`. In a terminal outside Claude, set them yourself before you run `bd`.
7. Build and check.
   ```
   make setup
   bash scripts/test-hooks.sh
   make check
   ```
   An existing clone from before the emqtt patch (PR #148) must also run `make setup` one time.
   It applies the patch and compiles emqtt again ([supply chain](/architecture/supply-chain.md),
   "Patch of emqtt").
   `scripts/test-hooks.sh` must pass. `make check` must end with `0 failures` and no warnings. If a step fails, stop and tell the owner. Do not change a test or a hook to make it pass.

## 2. Start of each session

Do these steps at the start of each session, also after `/clear` and after a switch from another machine.

1. Runner: owner. Make sure that the other machines are stopped and that their end of session is complete ([one active machine](#one-active-machine)). The last check of that rule comes after step 4.
2. Runner: owner. Start the session in the repo root with `claude --agent orchestrator`.
3. Runner: owner shell (use the `!` prefix in the session). Update the main checkout. It must be on `main` and clean.
   ```
   !git checkout main
   !git fetch origin
   !git pull --ff-only
   ```
   If `git pull --ff-only` fails, stop. Do not merge and do not reset. `git fetch origin` also updates the `origin/task/*` refs. Without it, section 3 gives wrong results.
4. Runner: orchestrator.
   ```
   bd dolt pull
   bd prime
   ```
   Now do the last check of [one active machine](#one-active-machine): `bd list --status in_progress --json` shows no claim with a live lease (fields `assignee`, `lease_expires_at`, `heartbeat_at`) that comes from machine A. The assignee is a role name, not a machine name. So a claim comes from machine A when its lease is not expired and the owner knows that an agent of that role ran on machine A. If you cannot tell, stop and ask the owner.
5. Runner: orchestrator. Do the session-start steps in [the orchestrator](/process/orchestrator.md#session-start-any-time-also-after-clear).
6. Runner: orchestrator. Find the stage of each task that is in progress ([find the current state](#3-find-the-current-state)).
7. Runner: orchestrator. Dispatch the next role as [the overview](/process/overview.md) and [the orchestrator dispatch rules](/process/orchestrator.md#dispatch-rules-performance-without-spaghetti) tell.

## 3. Find the current state

Runner: orchestrator. Use only these sources and commands:

| Question | Command |
|---|---|
| What is open, ready or blocked? | `bd list --status in_progress --json`, `bd ready --json`, `bd list --label needs-human` |
| What did each role do on a task? | `bd show <id> --json` and `bd comments <id> --json`: labels, RESULT comments, `Branch:` lines |
| Which PRs are open, and do their checks pass? | `gh pr list --head <branch>`, `gh pr checks <n>`, `gh pr view <n> --json headRefOid,commits` |
| Which commits are on a branch with no PR? | `git log --oneline origin/main..origin/<branch>` (correct only after the `git fetch origin` of section 2) |
| Which worktrees exist on this machine? | `git worktree list`, `git status` |

### The branch of a task

The branch of a task is the branch in the line `Branch: <name>` of the newest comment that starts with `ORCHESTRATOR`. If no such line exists, the branch is `task/<id>`. All role agents use this rule ([branch rules](#branch-rules)).

### Stage of a task that is in progress

First, find the kind of task from its `Files:` list. Then ask the questions for that kind in sequence. The first "no" gives the next step.

**Kind A: specs and docs only** (all files under `specs/`, or other docs; architect or spec-keeper task). There is no test stage.

1. Is there an architect (or spec-keeper) `RESULT: pass` comment with a commit? No → architect (or spec-keeper).
2. Is a PR open for the branch? No → the owner or the main session opens the PR.
3. Is there a reviewer RESULT comment for the current PR head, with no open `important` finding? No → reviewer. An `important` finding → architect again, on the same branch.
4. Has the task the label `security`, and is there no security-reviewer RESULT comment for the current PR head? → security-reviewer.
5. All yes → the PR waits for the owner's word to merge ([merge](/process/orchestrator.md#merge-h3)).

**Kind B: `.claude/**` files.** Only the main session writes `.claude/**`, except `.claude/hooks/test/**`.

1. Is there a test-author `RESULT: pass` comment, and a commit with a `Tests-Committed:` trailer on the branch? No → test-author.
2. Is there a main-session commit with the fix, and is a PR open for the branch? No → the main session (not the orchestrator, not a role agent) writes the fix and opens the PR.
3. Then the questions 3 to 6 of kind C.

**Kind C: code.**

1. Is there a commit with a `Tests-Committed:` trailer on the branch? No → test-author.
   - No PR yet: `git log origin/main..origin/<branch> --grep=^Tests-Committed:`.
   - PR open: `gh pr view <n> --json commits`, and look at the commit messages.
   - The test-author RESULT comment also names the commit.
2. Is a PR open for the branch? (`gh pr list --head <branch>`). No → implementer.
3. Is there a verifier `RESULT: pass` comment for the current PR head? No → verifier.
4. Is there a reviewer RESULT comment for the current PR head, with no open `important` finding? No → reviewer.
5. Has the task the label `security`, and is there no security-reviewer RESULT comment for the current PR head? → security-reviewer.
6. All yes → the PR waits for the owner's word to merge ([merge](/process/orchestrator.md#merge-h3)).
7. After the merge → spec-keeper, then the orchestrator closes the task.

A RESULT comment counts only for the PR head commit that it names (`headRefOid` of `gh pr view`). If the PR has new commits, run that role again.
A `RESULT: fail` means that the previous step must fix the problem first. Two failed attempts on one task → label `needs-human`.

### Claims from another machine

A task can have a claim from an agent on another machine. That agent does not run on this machine.

- Look at the claim and its lease in `bd show <id> --json`.
- If the lease is expired, the claim is stale. Release it with `bd unclaim <id> --force` before you dispatch the next role.
- If the lease is not expired, do not release it. Find out first if the other machine is still active. If you do not know, ask the owner.

## 4. End of each session

Do these steps at the end of each session, and always before a switch to another machine.

1. Runner: orchestrator. Every agent is finished or stopped. Each finished agent has its RESULT comment in beads. Run `git worktree list` to see the agent worktrees (`.claude/worktrees/*`).
2. Runner: owner shell. `git status` in the main checkout does not show uncommitted work in the agent worktrees, and the orchestrator cannot run `git status` with a path option. So run `git status` in each worktree path of the list from step 1, and commit or discard the work. Work that is not committed and pushed is lost at a machine switch.
3. Runner: owner shell. Every task branch is pushed: `git push origin <branch>` (a normal push). Work that is only in a local worktree or a local branch is lost to the other machine. The pre-push hook scans the commits and the beads export of this push.
4. Runner: owner shell. Scan the beads data, then push beads. **`bd dolt push` runs no hook and no scan.** The scan in `.githooks/pre-push` runs only on a `git push` of the code repo. So run the scan yourself immediately before each `bd dolt push`, also when there is no branch to push:
   ```
   (tmp="$(mktemp)" && trap 'rm -f "$tmp"' EXIT && DO_NOT_TRACK=1 DOLT_DISABLE_EVENT_FLUSH=1 bd export -o "$tmp" && bash scripts/denylist-scan.sh "$tmp" && DO_NOT_TRACK=1 DOLT_DISABLE_EVENT_FLUSH=1 bd dolt push)
   ```
   The subshell with the `trap` removes the temp file and keeps the exit status of the command chain. A failed export, scan or push gives a non-zero status. Do not add a `; rm` at the end, because it hides the failure.
   `bd dolt push` runs only if the export and the scan pass. `scripts/denylist-scan.sh` prints only the file name and the deny-list line number of a hit, never the matched text. The scan sees only the current export, not the Dolt history that `bd dolt push` sends ([beads setup](/process/beads.md)). If the scan fails, stop and tell the owner. Do not push. Do not bypass the scan. The orchestrator does not run `bd dolt push`, because it cannot run the scan.
5. Runner: owner shell. The main checkout is on `main` and clean (`git checkout main`, `git status`).
6. Runner: owner. Stop work on this machine before you start on the other machine.

## Rules

### One active machine

Only one machine is active at a time. If two machines write to beads at the same time, Dolt gets conflicts.
The switch is always: end of session on machine A (section 4), then start of session on machine B (section 2).

The check is by the owner. Before section 2 on machine B, the owner makes sure of these items:

- The Claude session on machine A is stopped.
- Section 4 on machine A is complete: the scan passed and `bd dolt push` passed.
- After `bd dolt pull` on machine B, `bd list --status in_progress --json` shows no claim with a live lease from an agent that ran on machine A (the assignee is a role name, so the owner decides from the lease and from what ran on machine A).

There is no lock that enforces this rule. See the open questions.

### Branch rules

- The branch of a task is in the newest `ORCHESTRATOR` comment line `Branch: <name>`. If no such line exists, it is `task/<id>` ([the branch of a task](#the-branch-of-a-task)).
- Make a new branch only from `origin/main`: `git fetch origin main`, then `git checkout -b <branch> origin/main`.
- **Never stack a branch on another task branch.** Do not make a child branch for each child task from its parent's branch. Each child task gets its own branch from `origin/main` and its own PR.
- **No merge commits on a task branch.** Never merge `main` into a task branch. The test-tamper check refuses a merge commit.
- Force push is blocked. So a branch that is pushed cannot be rebased or rewritten in place. A broken branch, or a branch with a rebase conflict, gets a replacement branch `task/<id>-r2` ([dispatch rules](/process/orchestrator.md#dispatch-rules-performance-without-spaghetti)). The orchestrator cannot make it. The orchestrator writes an `ORCHESTRATOR DISPATCH` comment with `Branch: task/<id>-r2` and the commits to copy, then dispatches the runner for the kind of task:
  - A code task (a commit with a `Tests-Committed` trailer and a `Verify:` command): the implementer.
  - A specs-only task: the main session makes the `-r2` branch from `origin/main`. The architect and the spec-keeper do not make it and do not open PRs; the main session also opens the PR of a specs-only task.
  - A `.claude/**` task: the main session.
  The runner makes the branch from `origin/main`, cherry-picks the commits, runs the trailer check and the `Verify:` command (if the task has them) before the push, pushes, opens the new PR, and only then closes the old PR with a note that names the new PR.
  - **Cherry-pick conflict in a commit with a `Tests-Committed` trailer:** the implementer runs `git cherry-pick --abort`, does not edit the test files, pushes nothing and reports `RESULT: fail`. The test-author makes the tests commit again on the `-r2` branch (the same `Branch:` line). Then the implementer runs the normal way and makes the tests pass.
  - **Cherry-pick conflict in a commit of the implementer with no trailer:** the implementer may resolve it, only in files that are not test files, and names each resolved file in the RESULT comment. It never resolves a conflict in a test file.
- A fix that a review finds on an open PR goes on that PR's branch. The orchestrator writes `Branch: <PR branch>` in an `ORCHESTRATOR` comment on the fix task before the dispatch.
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
- Open question: the one-active-machine rule has no lock. A possible control: a beads marker (for example a pinned issue with the name of the active machine) that section 2 sets and section 4 clears. The marker does not stop a race, because both machines read it before a pull. The owner decides.
- Concern: no hook runs the scan before `bd dolt push`. The scan in section 4 step 4 is a written rule only. Beads data can go to the work repo without a scan if a session runs `bd dolt push` alone. A hook or a wrapper needs a follow-up task.
- Concern: no written rule names who opens the PR of a kind A or kind B task. The implementer opens the PR of a kind C task only. This page says "the owner or the main session". The main session also opens the PR of a specs-only task and of a `.claude/**` task, and makes their `-r2` branch.

# Citations

1. [The orchestrator](/process/orchestrator.md)
2. [Development process overview](/process/overview.md)
3. [Roles](/process/roles.md)
4. [beads issue database](/process/beads.md)
5. [Guardrails](/process/guardrails.md)
6. [Merge on the owner's word](/decisions/0012-merge-on-owner-word.md)
7. [Toolchain versions](/decisions/0009-toolchain-versions.md)
