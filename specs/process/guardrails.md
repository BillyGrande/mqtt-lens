---
type: process
title: Guardrails
description: Hooks, git hooks and CI, REVIEW.md, CLAUDE.md verification block and GitHub settings.
status: draft
tags: [process, guardrails, security]
generated:
  by: claude-sonnet-5-5
  at: 2026-12-07T19:56:00Z
x-mqttlens-source: docs/DEVELOPMENT.md §7
---

# Guardrails

## Hooks (`.claude/settings.json` in the repo; each block explains itself)

| Hook | Rule |
|---|---|
| PreToolUse (Bash) | Block `gh pr merge` and merges through `gh api` for every role agent. Allow only `gh pr merge <n> --rebase` for the main session (no `agent_type`) and the orchestrator; block all other merge methods and flags. The owner's word for the merge is a written rule, not a hook ([0012](/decisions/0012-merge-on-owner-word.md)). Block `git push` to `main`, `git push --force`, `git reset --hard` on `main`. |
| PreToolUse (Bash), role agents | `bash-policy.sh`: block the Claude CLI for every role agent (any `agent_type`, the orchestrator too). The main session may start it. See "Claude CLI block (as built)" below (ml-1a7.12.1). |
| PreToolUse (Bash) | Before `gh` or `git push`: the active gh account must be `BillyGrande`. Else block: "run `gh auth switch --user BillyGrande`". |
| PreToolUse (Bash) | Block `gh release`, `git tag` and image pushes (H5 is owner-only). |
| PreToolUse (Read/Bash) | Block reads of `.env*`, `*.pem`, `*.key`, `secrets/**`, `~/.ssh`, `~/.config/gh`. |
| PreToolUse (Edit/Write) | `guard.sh`: block writes outside the role's paths (by `agent_type`, [roles](/process/roles.md)). For `implementer`: block edits to the files that the `tests-committed` SHA added. |
| PreToolUse (Bash, orchestrator) | `guard.sh`: allow only the commands in [orchestrator enforcement](/process/orchestrator.md). |
| SubagentStop | Block the stop until the task has a `RESULT:` comment ([roles](/process/roles.md)). |
| SubagentStart, SubagentStop | `readonly-check.sh`: for `verifier`, `reviewer`, `security-reviewer` and `scout`, save the HEAD and `git status` at start. At stop, block (exit 2) if a file changed or a commit was made. Name the changed paths. Fail closed for these roles. |
| SessionStart | `bd prime` (from beads). |
| PostToolUse (Edit/Write `lib/**`) | Fast check for `raw(`, `{:safe,`, `String.to_atom`, `keys: :atoms`. |

## Claude CLI block (as built)

Why: a role agent with `Bash` could start a nested Claude CLI. `--agent emergency` starts a
session with the `emergency` role that the owner did not start. A start with no `--agent`
gives a session with no `agent_type`, which `guard.sh` treats as the main session. The
variable `CLAUDECODE` is not a control, because `env -u CLAUDECODE` removes it.

What `bash-policy.sh` blocks (exit 2, PR #42, ml-1a7.12.1, .1, .2, .4, .5, .7, .8, .10, .12):

- A command word `claude` or `claude-code`, also with a path (`~/.local/bin/claude`), for
  every `agent_type`. The main session (no `agent_type`) is not blocked.
- The word behind wrappers and their options (`env`, a `VAR=` prefix, `command`, `exec`,
  `xargs`, `nohup`, `timeout` and others), behind shell keywords and redirections (also
  `>|`, `2>|`, `|&`, `<>`), and behind launchers.
- Package runners (for example `npx @anthropic-ai/claude-code`).
- A command substitution (`$( )` and backticks): the inner text is checked, then it stands
  as one word.
- `mix do` and `mix cmd` (with `,` and `+` separators, also nested) and `find -exec`.
- A lookup is not a start: `command -v claude` and `command -V claude` give no block.
- A command longer than 200000 bytes is blocked, so that a slow scan cannot hit the hook
  timeout and fail open.

Backslash-newline: the hook checks two views of the command and blocks if either view
blocks. View 1 is the scanner, which joins a backslash-newline only where bash does (not
inside single quotes, not in a comment, only at the top level, and after an odd run of
backslashes). View 2 is a plain join after each odd run of backslashes in any state. The
second view covers a scanner that has a wrong state, for example after an apostrophe in a
here-document. The same rules apply to the merge, force-push and push-to-`main` checks.

Orchestrator merge: only `gh pr merge <n> --rebase` and the options that do not change the
method. A lone `-s` or `-m`, a combined short flag such as `-sd` or `-ds`, `--squash`,
`--merge` and `--admin` are blocked, also when a backslash-newline splits the command.

Text that names the CLI: the hook splits a shell string on `; & | ( ) { }` and backticks
also inside quotes. A `bd comment` or `gh pr comment` text with `claude` after one of these
characters can give a false block (ml-1a7.12.1.3). In `bd` and `gh` text, write "the CLI",
or use `--stdin` or `--body-file`. A false block is fail safe.

### Residual risk

This is a deny-list on the text of the command. It matches names only. Copies and renamed
binaries, interpreters (`python`, `node cli.js`), a shell that reads the command from stdin,
variable indirection (`git $X`) and unknown launchers are not seen. This is the
ml-1a7.10.8 class. The control that closes it is the sandbox of milestone M8. Open
items, all in the beads tracker:

| Id | Level | Gap |
|---|---|---|
| ml-1a7.12.1.13 | important | Old-style backticks: bash changes `\\` to `\` before it parses the inner text, so `` x=`git push origin task/x \\<newline> --force` `` is one command for bash. Both views count an even run and do not join. Force push, push to `main`, the orchestrator merge flags and a main-session `--squash` can pass. The CLI block is not affected. Planned fix: a third view. |
| ml-1a7.12.1.6 | nit | Run time on long launcher commands, false blocks after launchers and runners, small residual routes. |
| ml-1a7.12.1.9 | nit | `mix do --app x cmd <cli>` is not seen. It runs only in an umbrella project. |
| ml-1a7.12.1.11 | nit | Rare joins where bash does not join: a `$( )` text in a comment is scanned again, a case pattern `)` in `$( )`, `$$'`. The `$$'` form is fixed. |
| ml-1a7.12.1.14 | nit | A wrong here-document skip puts the scanner in the double-quote state, so both views join a comment line and hide the next command. |
| ml-1a7.12.1.15 | nit | A command below the 200000 limit can still run longer than the 60 s hook timeout (here-document skip, many substitutions). The limit counts characters, not bytes. |

Planned: ml-1a7.12.4 replaces the text check with a real bash parser. This closes the
backtick gap, the quote and here-document state errors and the false blocks. Until it is
merged, treat the hook as a guard against error, not as a security boundary.

## Git hooks and CI

| Check | Where |
|---|---|
| Employer-identifier scan on the diff, the commit message and the beads export. The deny-list is **outside** the repo (`~/.config/mqtt-lens/denylist` + a CI secret), so the list itself is not public. | pre-commit, pre-push, CI |
| Repo-local git identity = `BillyGrande` + GitHub noreply address | pre-commit |
| Test tampering: files that the `tests-committed` SHA added are unchanged after it | CI |
| All gates from [supply chain](/architecture/supply-chain.md) (`make check`) | CI |
| Integration: EMQX 6.2.2 + Keycloak in Docker Compose (`make integration`) | CI |
| Weekly scheduled scan: `mix deps.audit`, `mix hex.audit`, `sobelow` on `main` | CI (cron) |

## REVIEW.md (repo root, read by the reviewer agents)

- Three passes, each finding tagged: **Bugs**, **Security** (threat model T1–T20), **Compliance**
  (matches the spec, the task and DESIGN principles).
- Severity: "Reserve Important for findings that would break behavior, leak data or breach a
  policy." Style and naming are nits.
- "Report at most five nits per review; summarize the rest as a count."
- Exclude what CI already enforces (format, Credo, Sobelow rules) and generated files.
- Findings do not approve or block alone. The owner decides at H3.

## CLAUDE.md verification block

```
make check        must end with "0 failures" and no warnings. Never skip or delete a failing test.
make integration  needs Docker. Must end with "0 failures".
make lint         zero warnings (format, credo --strict, sobelow).
Fix the code, not the test.
```

## GitHub (personal account `BillyGrande`, public repo)

- Branch protection on `main`: PR required, all checks required, no force push, linear history.
- No required approvals (an owner cannot approve their own PR). The owner decides each merge. The owner
  merges by hand, or the main session or the orchestrator runs the rebase merge on the owner's word
  ([0012](/decisions/0012-merge-on-owner-word.md)).
- Secret scanning + push protection, Dependabot alerts and updates, private vulnerability
  reporting, `SECURITY.md`.
- Actions: minimum `permissions:`, actions pinned by commit SHA, no secrets for PRs from forks,
  `pull_request` (never `pull_request_target`) for untrusted code.

# Citations

1. [Roles](/process/roles.md)
2. [Threat model](/architecture/threat-model.md)
3. [Merge on the owner's word](/decisions/0012-merge-on-owner-word.md)
