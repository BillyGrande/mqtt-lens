#!/usr/bin/env bash
# Tests for .claude/hooks/guard.sh: pipe JSON fixtures, check exit codes.
# Exit 0 = allow, exit 2 = block.
set -u

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
guard="$here/../guard.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
repo="$work/repo"
outside="$work/outside"
mkdir -p "$repo" "$outside"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

# Fixture repo: main, then a task branch with a tests commit (trailer) and an impl commit.
git -C "$repo" init -q -b main
mkdir -p "$repo/specs" "$repo/lib" "$repo/test"
echo base >"$repo/README.md"
git -C "$repo" add -A
git -C "$repo" commit -q -m "base"
git -C "$repo" checkout -q -b task/ml-test
echo t >"$repo/test/foo_test.exs"
git -C "$repo" add -A
git -C "$repo" commit -q -m "tests first

Tests-Committed: ml-test"
echo i >"$repo/lib/impl.ex"
git -C "$repo" add -A
git -C "$repo" commit -q -m "impl"
ln -s "$outside" "$repo/specs/escape"
mkdir -p "$repo/.claude"
ln -s "$repo/.claude" "$repo/lnk_claude"

pass=0
fail=0

# check NAME EXPECTED_EXIT JSON
check() {
  local name="$1" want="$2" json="$3" got
  printf '%s' "$json" | bash "$guard" >/dev/null 2>&1
  got=$?
  if [ "$got" -eq "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $name (want $want, got $got)"
  fi
}

# edit ROLE TOOL PATH [CWD]
edit() {
  local role="$1" tool="$2" path="$3" cwd="${4:-$repo}"
  if [ -n "$role" ]; then
    jq -nc --arg r "$role" --arg t "$tool" --arg p "$path" --arg c "$cwd" \
      '{agent_type:$r,tool_name:$t,cwd:$c,tool_input:(if $t=="NotebookEdit" then {notebook_path:$p} else {file_path:$p} end)}'
  else
    jq -nc --arg t "$tool" --arg p "$path" --arg c "$cwd" \
      '{tool_name:$t,cwd:$c,tool_input:{file_path:$p}}'
  fi
}

# bashj ROLE COMMAND
bashj() {
  jq -nc --arg r "$1" --arg c "$2" --arg d "$repo" \
    '{agent_type:$r,tool_name:"Bash",cwd:$d,tool_input:{command:$c}}'
}

# agentj ROLE TOOL SUBAGENT_TYPE: an Agent/Task tool call. Empty ROLE = main session (no agent_type).
agentj() {
  if [ -n "$1" ]; then
    jq -nc --arg r "$1" --arg t "$2" --arg s "$3" --arg d "$repo" \
      '{agent_type:$r,tool_name:$t,cwd:$d,tool_input:{subagent_type:$s,prompt:"x",description:"x"}}'
  else
    jq -nc --arg t "$2" --arg s "$3" --arg d "$repo" \
      '{tool_name:$t,cwd:$d,tool_input:{subagent_type:$s,prompt:"x",description:"x"}}'
  fi
}

# --- No role / unknown role: allow
check "main session writes anywhere" 0 "$(edit "" Write "$repo/lib/a.ex")"
check "main session writes specs" 0 "$(edit "" Edit "specs/a.md")"
check "unknown agent_type allowed" 0 "$(edit "mystery" Write "lib/a.ex")"

# --- architect / spec-keeper: specs/** only
check "architect writes specs" 0 "$(edit architect Write specs/a.md)"
check "architect writes nested specs" 0 "$(edit architect Edit specs/process/b.md)"
check "architect absolute path in root" 0 "$(edit architect Write "$repo/specs/a.md")"
check "architect blocked from lib" 2 "$(edit architect Write lib/a.ex)"
check "architect blocked from root file" 2 "$(edit architect Write README.md)"
check "spec-keeper writes specs" 0 "$(edit spec-keeper Edit specs/a.md)"
check "spec-keeper blocked from test" 2 "$(edit spec-keeper Write test/a.exs)"

# --- test-author / implementer: lib test assets config priv
for d in lib test assets config priv; do
  check "test-author writes $d" 0 "$(edit test-author Write "$d/x.txt")"
  check "implementer writes $d" 0 "$(edit implementer Write "$d/x.txt")"
done
check "test-author blocked from specs" 2 "$(edit test-author Write specs/a.md)"
check "implementer blocked from specs" 2 "$(edit implementer Edit specs/a.md)"
check "implementer blocked from hooks" 2 "$(edit implementer Write .claude/hooks/guard.sh)"
check "implementer blocked from settings" 2 "$(edit implementer Write .claude/settings.json)"
check "prefix confusion libx" 2 "$(edit test-author Write libx/a.ex)"
check "bare dir name without file" 2 "$(edit test-author Write lib)"

# --- implementer: deny-list (owner decision 2026-12-04, ml-1a7.10)
# The implementer writes anywhere in the repo except .claude, .git, .githooks, .beads and specs.
for p in Makefile mix.exs mix.lock README.md scripts/ci/coverage.sh scripts/ci/new.sh \
  .github/workflows/ci.yml rel/env.sh.eex libx/a.ex docs/a.md .gitignore .credo.exs; do
  check "implementer writes $p" 0 "$(edit implementer Write "$p")"
done
check "implementer Edit root file" 0 "$(edit implementer Edit Makefile)"
check "implementer absolute root file" 0 "$(edit implementer Write "$repo/mix.exs")"
for p in .claude/settings.json .claude/settings.local.json .claude/agents/implementer.md \
  .claude/hooks/bash-policy.sh .claude/hooks/new.sh .claude/x .git .git/config .git/hooks/pre-commit \
  .githooks/pre-commit .githooks .beads/issues.jsonl .beads specs specs/x.md specs/process/roles.md; do
  check "implementer blocked from $p" 2 "$(edit implementer Write "$p")"
done
check "implementer blocked from .claude via dot segment" 2 "$(edit implementer Write ./.claude/./settings.json)"
check "implementer blocked from .claude via absolute" 2 "$(edit implementer Write "$repo/.claude/settings.json")"
check "implementer blocked from .git via .." 2 "$(edit implementer Write lib/../.git/config)"
check "implementer blocked from repo root itself" 2 "$(edit implementer Write "$repo")"
check "implementer blocked: symlink into .claude" 2 "$(edit implementer Write lnk_claude/settings.json)"
check "implementer MultiEdit .claude" 2 "$(edit implementer MultiEdit .claude/settings.json)"
check "implementer NotebookEdit .beads" 2 "$(edit implementer NotebookEdit .beads/n.ipynb)"
# Agent instruction and tool files (ml-1a7.10.1), case (ml-1a7.10.2), nested .git (ml-1a7.10.3).
for p in CLAUDE.md CLAUDE.local.md AGENTS.md REVIEW.md .mcp.json lib/CLAUDE.md test/sub/CLAUDE.local.md \
  docs/AGENTS.md claude.md Claude.Local.md review.md .MCP.json \
  .Claude/settings.json .CLAUDE/hooks/guard.sh .GITHOOKS/pre-commit .Beads/x Specs/a.md SPECS/x.md .GIT/config \
  lib/.git/config deps/x/.git .Git; do
  check "implementer blocked from $p" 2 "$(edit implementer Write "$p")"
done
check "implementer Edit blocked from CLAUDE.md" 2 "$(edit implementer Edit CLAUDE.md)"
check "implementer: lib/REVIEW.md is not the root REVIEW.md" 0 "$(edit implementer Write lib/REVIEW.md)"
check "implementer: CLAUDE.md.bak is allowed" 0 "$(edit implementer Write docs/CLAUDE.md.bak)"
check "implementer: .gitignore is not .git" 0 "$(edit implementer Write lib/.gitignore)"
check "implementer: .claudex is not .claude" 0 "$(edit implementer Write .claudex/a)"
check "implementer: specsx is not specs" 0 "$(edit implementer Write specsx/a.md)"
check "implementer MultiEdit lib" 0 "$(edit implementer MultiEdit lib/a.ex)"
check "implementer NotebookEdit test" 0 "$(edit implementer NotebookEdit test/n.ipynb)"
check "implementer NotebookEdit specs" 2 "$(edit implementer NotebookEdit specs/n.ipynb)"
check "implementer Write without path" 2 "$(jq -nc --arg c "$repo" '{agent_type:"implementer",tool_name:"Write",cwd:$c,tool_input:{}}')"

# --- test-author: hook tests (owner decision 2026-11-28, ml-1a7.7)
check "test-author writes hook test" 0 "$(edit test-author Write .claude/hooks/test/policy_test.sh)"
check "test-author edits hook test" 0 "$(edit test-author Edit .claude/hooks/test/guard_test.sh)"
check "test-author writes new hook test" 0 "$(edit test-author Write .claude/hooks/test/new_test.sh)"
check "test-author blocked from guard.sh" 2 "$(edit test-author Edit .claude/hooks/guard.sh)"
check "test-author blocked from bash-policy.sh" 2 "$(edit test-author Edit .claude/hooks/bash-policy.sh)"
check "test-author blocked from settings" 2 "$(edit test-author Write .claude/settings.json)"
check "test-author blocked from agents" 2 "$(edit test-author Write .claude/agents/test-author.md)"
check "test-author blocked from hooks/testx" 2 "$(edit test-author Write .claude/hooks/testx/a.sh)"
check "test-author blocked from hooks/test dir name" 2 "$(edit test-author Write .claude/hooks/test)"
check "test-author blocked from hooks/test via .." 2 "$(edit test-author Write .claude/hooks/test/../guard.sh)"
check "implementer blocked from hook test" 2 "$(edit implementer Write .claude/hooks/test/policy_test.sh)"
check "implementer Edit blocked from hook test" 2 "$(edit implementer Edit .claude/hooks/test/guard_test.sh)"

# --- Path attacks
check "traversal out of specs" 2 "$(edit architect Write specs/../lib/a.ex)"
check "traversal out of repo" 2 "$(edit implementer Write lib/../../outside/a)"
check "traversal even if it lands inside" 2 "$(edit implementer Write lib/../lib/a.ex)"
check "absolute outside root" 2 "$(edit implementer Write /etc/passwd)"
check "absolute sibling prefix of root" 2 "$(edit implementer Write "$repo-evil/lib/a.ex")"
check "symlink escape" 2 "$(edit architect Write specs/escape/x.md)"
check "dot segment normalised" 0 "$(edit implementer Write ./lib/./a.ex)"
check "cwd not a git repo" 2 "$(edit implementer Write lib/a.ex "$outside")"
check "absolute path from subdir cwd" 0 "$(edit implementer Write "$repo/lib/a.ex" "$repo/lib")"

# --- emergency (owner decision 2026-12-04, ml-1a7.11): implementer paths plus .githooks, .beads, specs.
for p in lib/a.ex Makefile mix.exs scripts/ci/test-tamper.sh .github/workflows/ci.yml \
  .githooks/pre-commit .beads/issues.jsonl .beads/config.yaml specs/a.md specs/process/roles.md; do
  check "emergency writes $p" 0 "$(edit emergency Write "$p")"
done
check "emergency Edit .githooks" 0 "$(edit emergency Edit .githooks/pre-push)"
for p in .claude/settings.json .claude/hooks/guard.sh .claude/agents/emergency.md .claude/hooks/test/guard_test.sh \
  .Claude/settings.json .git .git/config .GIT/config lib/.git/config CLAUDE.md lib/CLAUDE.md CLAUDE.local.md \
  AGENTS.md REVIEW.md .mcp.json; do
  check "emergency blocked from $p" 2 "$(edit emergency Write "$p")"
done
check "emergency blocked: symlink into .claude" 2 "$(edit emergency Write lnk_claude/settings.json)"
check "emergency blocked: traversal" 2 "$(edit emergency Write lib/../.claude/x)"
check "emergency blocked: outside root" 2 "$(edit emergency Write /etc/passwd)"
check "tamper: emergency edits committed test" 2 "$(edit emergency Edit test/foo_test.exs)"
check "tamper: emergency other test file allowed" 0 "$(edit emergency Write test/other_test.exs)"

# --- No-write roles
for r in verifier reviewer security-reviewer scout orchestrator; do
  check "$r blocked from Write" 2 "$(edit "$r" Write lib/a.ex)"
  check "$r blocked from Edit specs" 2 "$(edit "$r" Edit specs/a.md)"
done
check "verifier can read" 0 "$(edit verifier Read lib/a.ex)"
check "verifier can run Bash" 0 "$(bashj verifier "make check")"
check "implementer can run Bash" 0 "$(bashj implementer "mix test")"

# --- Fail closed on bad input
check "bad JSON blocked" 2 "not json{"
check "empty input blocked" 2 ""
check "non-string agent_type blocked" 2 '{"agent_type":5,"tool_name":"Write","tool_input":{"file_path":"lib/a"}}'

# --- Orchestrator Bash allow-list
for c in "bd ready --json" "bd show ml-1" "git status" "git log --oneline" "git worktree list" \
  "git worktree remove /tmp/wt" "gh pr view 3" "gh pr list" "gh pr checks 3" "  bd ready"; do
  check "orchestrator allows: $c" 0 "$(bashj orchestrator "$c")"
done
# shellcheck disable=SC2016 # literal $ and backtick are the intended inputs
for c in "git push" "rm -rf x" "gh pr merge 3" "git worktree add x" "ls" "bdx ready" "git statusx" "" \
  "bd ready; rm x" "bd ready && rm x" "bd ready || rm x" "bd ready | sh" 'bd ready `id`' \
  'bd ready $(id)' "bd ready > f" "bd ready < f" "git status & rm x" $'bd ready\nrm x' 'bd show $HOME'; do
  check "orchestrator blocks: $c" 2 "$(bashj orchestrator "$c")"
done
for c in "gh pr merge 12 --rebase" "gh pr merge 12 --rebase --delete-branch"; do
  check "orchestrator allows: $c" 0 "$(bashj orchestrator "$c")"
done
for c in "gh pr merge 12" "gh pr merge 12 --squash" "gh pr merge 12 --admin" "gh pr merge 12 --rebase --admin" \
  "gh pr merge 12 --rebase --auto" "gh pr merge --rebase 12" "gh pr merge abc --rebase" "gh pr merge --rebase" \
  "gh pr merge 12 --rebase --delete-branch --admin" "gh pr merge 12 --rebase extra" "gh pr merge  12x --rebase" \
  "gh pr merge 12 --rebase; rm x" "gh pr merge 12 --rebase && rm x" "gh pr merge 12 --rebase > f"; do
  check "orchestrator blocks: $c" 2 "$(bashj orchestrator "$c")"
done
check "orchestrator blocks: git log --output=FILE" 2 "$(bashj orchestrator "git log --output=lib/x.ex -1")"
check "orchestrator blocks: git log --output FILE" 2 "$(bashj orchestrator "git log --output lib/x.ex -1")"
check "orchestrator Bash without command" 2 "$(jq -nc --arg d "$repo" '{agent_type:"orchestrator",tool_name:"Bash",cwd:$d,tool_input:{}}')"

# --- Test-tamper (implementer only)
check "tamper: implementer edits committed test" 2 "$(edit implementer Edit test/foo_test.exs)"
check "tamper: absolute path" 2 "$(edit implementer Edit "$repo/test/foo_test.exs")"
check "tamper: dot segment path" 2 "$(edit implementer Edit test/./foo_test.exs)"
check "tamper: other test file allowed" 0 "$(edit implementer Write test/other_test.exs)"
check "tamper: impl file added without trailer allowed" 0 "$(edit implementer Edit lib/impl.ex)"
check "tamper: test-author may edit its own test" 0 "$(edit test-author Edit test/foo_test.exs)"

# --- Only the main session starts emergency (ml-1a7.11.1)
check "main session starts emergency" 0 "$(agentj "" Agent emergency)"
check "main session starts emergency (Task)" 0 "$(agentj "" Task emergency)"
check "main session starts implementer" 0 "$(agentj "" Agent implementer)"
for r in orchestrator implementer test-author reviewer general-purpose emergency; do
  check "$r cannot start emergency" 2 "$(agentj "$r" Agent emergency)"
  check "$r cannot start emergency (Task)" 2 "$(agentj "$r" Task emergency)"
done
check "orchestrator cannot start Emergency (case)" 2 "$(agentj orchestrator Agent Emergency)"
check "orchestrator cannot start emergency with spaces" 2 "$(agentj orchestrator Agent " emergency ")"
check "orchestrator starts implementer" 0 "$(agentj orchestrator Agent implementer)"
check "orchestrator starts verifier" 0 "$(agentj orchestrator Agent verifier)"
check "agent call: subagent_type not a string, from a role" 2 "$(jq -nc --arg d "$repo" '{agent_type:"orchestrator",tool_name:"Agent",cwd:$d,tool_input:{subagent_type:["emergency"]}}')"
check "agent call: no subagent_type, from a role" 0 "$(jq -nc --arg d "$repo" '{agent_type:"orchestrator",tool_name:"Agent",cwd:$d,tool_input:{prompt:"x"}}')"

# --- Nested .claude, .claude-plugin, .mcp.json, .gitattributes (ml-1a7.10.6, ml-1a7.10.7)
for r in implementer emergency; do
  for p in lib/.claude/settings.json test/.claude/agents/x.md lib/.claude/skills/x/SKILL.md \
    .claude-plugin/plugin.json lib/.claude-plugin/x lib/.mcp.json .gitattributes lib/.gitattributes \
    .GITATTRIBUTES lib/.Claude/x; do
    check "$r blocked from $p" 2 "$(edit "$r" Write "$p")"
  done
  check "$r: .claudex/a still allowed" 0 "$(edit "$r" Write .claudex/a)"
  check "$r: lib/claude_helper.ex allowed" 0 "$(edit "$r" Write lib/claude_helper.ex)"
done

# --- Locale (ml-1a7.10.9): guard.sh fixes its own locale, so a caller's locale cannot change the case compare.
if grep -q '^export LC_ALL=C$' "$guard"; then pass=$((pass + 1)); else
  fail=$((fail + 1))
  echo "FAIL: guard.sh does not set LC_ALL=C"
fi
if locale -a 2>/dev/null | grep -qi '^tr_TR'; then
  printf '%s' "$(edit implementer Write .GITATTRIBUTES)" | LC_ALL=tr_TR.UTF-8 bash "$guard" >/dev/null 2>&1
  if [ $? -eq 2 ]; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL: tr_TR locale: .GITATTRIBUTES not blocked"
  fi
fi

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ] && [ "$pass" -ge 20 ]
