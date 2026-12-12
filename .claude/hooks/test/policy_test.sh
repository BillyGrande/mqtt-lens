#!/usr/bin/env bash
# shellcheck disable=SC2016
# Tests for bash-policy.sh, read-policy.sh, lib-check.sh, require-result.sh.
# Fixtures are JSON on stdin. bd and gh are PATH shims; the real ones are never called.
# Hook input fields used (Claude Code hooks docs): tool_name, tool_input.command,
# tool_input.file_path, cwd, transcript_path, agent_transcript_path, stop_hook_active,
# last_assistant_message.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS="$(cd "$HERE/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/shims" "$TMP/home/.ssh" "$TMP/home/.config/gh" "$TMP/bd"
export STUB_LOG="$TMP/stub.log"
export BD_STUB_DIR="$TMP/bd"
: >"$STUB_LOG"

cat >"$TMP/shims/bd" <<'SH'
#!/usr/bin/env bash
echo "bd $*" >>"$STUB_LOG"
[ "${BD_STUB_FAIL:-}" = 1 ] && exit 1
if [ "${1:-}" = comments ]; then
  f="$BD_STUB_DIR/$2.json"
  if [ -f "$f" ]; then cat "$f"; else echo '[]'; fi
  exit 0
fi
exit 0
SH
cat >"$TMP/shims/gh" <<'SH'
#!/usr/bin/env bash
echo "gh $*" >>"$STUB_LOG"
[ "${GH_STUB_FAIL:-}" = 1 ] && exit 1
if [ "${1:-}" = api ] && [ "${2:-}" = user ]; then
  echo "${GH_STUB_LOGIN:-}"
  exit 0
fi
exit 0
SH
chmod +x "$TMP/shims/bd" "$TMP/shims/gh"

export HOME="$TMP/home"
export PATH="$TMP/shims:$PATH"
export MQTTLENS_GH_LOGIN=BillyGrande

# Git repos (local only): one on main, one on a feature branch.
mkrepo() {
  git init -q -b "$2" "$1"
  git -C "$1" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false \
    commit -q --allow-empty -m init
}
MAINREPO="$TMP/mainrepo"
FEATREPO="$TMP/featrepo"
mkrepo "$MAINREPO" main
mkrepo "$FEATREPO" task/x

# Project dir for read-policy and lib-check.
PROJ="$TMP/proj"
mkdir -p "$PROJ/secrets" "$PROJ/lib/app" "$PROJ/test" "$PROJ/notes"
echo "K=v" >"$PROJ/.env"
echo "hi" >"$PROJ/README.md"
echo "x" >"$PROJ/notes/secrets.md"
ln -s "$PROJ/.env" "$PROJ/link.txt"

PASS=0
FAIL=0
RC=0
ERR=""

# run <script> <json> [env args...]
run() {
  local script="$1" json="$2"
  shift 2
  ERR="$(printf '%s' "$json" | env "$@" bash "$HOOKS/$script" 2>&1 >/dev/null)"
  RC=$?
}

# check <name> <want-rc> <stderr-pattern-or-empty> <script> <json> [env args...]
check() {
  local name="$1" want="$2" pat="$3"
  shift 3
  run "$@"
  if [ "$RC" -ne "$want" ]; then
    FAIL=$((FAIL + 1))
    echo "FAIL: $name (want rc=$want, got rc=$RC) $ERR" | head -3
    return
  fi
  if [ -n "$pat" ] && ! printf '%s' "$ERR" | grep -qF -- "$pat"; then
    FAIL=$((FAIL + 1))
    echo "FAIL: $name (stderr lacks: $pat) got: $ERR" | head -3
    return
  fi
  PASS=$((PASS + 1))
  echo "ok:   $name"
}

bj() { jq -nc --arg c "$1" --arg d "${2:-$FEATREPO}" \
  '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},cwd:$d}'; }
rj() { jq -nc --arg p "$1" --arg d "${2:-$PROJ}" \
  '{hook_event_name:"PreToolUse",tool_name:"Read",tool_input:{file_path:$p},cwd:$d}'; }
wj() { jq -nc --arg p "$1" --arg t "${2:-Write}" --arg d "$PROJ" \
  '{hook_event_name:"PostToolUse",tool_name:$t,tool_input:{file_path:$p},cwd:$d}'; }

# ---------------------------------------------------------------- bash-policy.sh
B=bash-policy.sh
check "bp allow ls" 0 "" $B "$(bj 'ls -la')"
check "bp allow git status" 0 "" $B "$(bj 'git status')"
check "bp allow git commit" 0 "" $B "$(bj 'git commit -m docs' "$MAINREPO")"
check "bp block gh pr merge" 2 "" $B "$(bj 'gh pr merge 123')"
check "bp block gh pr merge flags" 2 "" $B "$(bj 'gh pr merge --squash --auto 5')"
check "bp block gh -R pr merge" 2 "" $B "$(bj 'gh -R o/r pr merge 5')"
check "bp block chained merge" 2 "" $B "$(bj 'echo hi && gh pr merge 1')"
check "bp block bash -c merge" 2 "" $B "$(bj "bash -c 'gh pr merge 1'")"
check "bp block gh api merge endpoint" 2 "" $B "$(bj 'gh api -X PUT repos/o/r/pulls/3/merge')"

# Merge on the owner's word (ml-2p3.13): main session and orchestrator, --rebase only.
bja() { jq -nc --arg c "$1" --arg a "$2" --arg d "$FEATREPO" \
  '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},cwd:$d,agent_type:$a}'; }
check "bp allow main session merge --rebase" 0 "" $B "$(bj 'gh pr merge 5 --rebase')"
check "bp allow main session merge --rebase --delete-branch" 0 "" $B "$(bj 'gh pr merge 5 --rebase --delete-branch')"
check "bp allow main session merge flag first" 0 "" $B "$(bj 'gh pr merge --rebase 5')"
check "bp allow orchestrator merge --rebase" 0 "" $B "$(bja 'gh pr merge 5 --rebase' orchestrator)"
for r in implementer emergency verifier general-purpose test-author reviewer security-reviewer architect spec-keeper scout; do
  check "bp block $r merge --rebase" 2 "" $B "$(bja 'gh pr merge 5 --rebase' "$r")"
done
check "bp block merge without --rebase" 2 "" $B "$(bj 'gh pr merge 5')"
check "bp block orchestrator merge without --rebase" 2 "" $B "$(bja 'gh pr merge 5' orchestrator)"
check "bp block merge --rebase --admin" 2 "" $B "$(bj 'gh pr merge 5 --rebase --admin')"
check "bp block merge --rebase --auto" 2 "" $B "$(bj 'gh pr merge 5 --rebase --auto')"

# Nested Claude CLI (ml-1a7.12.1): a role agent cannot start a new Claude session.
# The main session (no agent_type) may.
for r in implementer emergency test-author verifier reviewer security-reviewer architect spec-keeper scout orchestrator general-purpose; do
  for c in 'claude -p hi' 'claude -p --agent emergency hi' 'claude --agent emergency' 'claude' \
    'env -u CLAUDECODE claude -p hi' 'CLAUDECODE= claude -p hi' '/usr/local/bin/claude -p hi' '~/.local/bin/claude -p x' \
    'exec claude -p hi' 'nohup claude -p hi' 'timeout 60 claude -p hi' 'echo x | claude -p' 'ls && claude -p hi' \
    "bash -c 'claude -p hi'" "sh -c \"env -u CLAUDECODE claude -p --agent emergency x\"" 'eval claude -p hi' \
    'claude-code -p hi' 'npx @anthropic-ai/claude-code -p hi' 'npx -y @anthropic-ai/claude-code@latest -p hi' \
    'bunx @anthropic-ai/claude-code -p hi' 'pnpx claude -p hi' 'npx claude -p hi'; do
    check "bp block $r: $c" 2 "" $B "$(bja "$c" "$r")"
  done
done
check "bp allow main session claude -p" 0 "" $B "$(bj 'claude -p hi')"
check "bp allow main session npx claude-code" 0 "" $B "$(bj 'npx @anthropic-ai/claude-code --version')"
check "bp allow role: grep claude" 0 "" $B "$(bja 'grep -rn claude lib' implementer)"
check "bp allow role: cat CLAUDE.md" 0 "" $B "$(bja 'cat CLAUDE.md' implementer)"
check "bp allow role: npx prettier" 0 "" $B "$(bja 'npx prettier --check .' implementer)"
check "bp allow role: ls .claude" 0 "" $B "$(bja 'ls .claude/agents' reviewer)"
# ml-3qc.1: a URL in a quoted gh argument or a heredoc body is not a command word.
PRLINE='🤖 Generated with [Claude Code](https://claude.com/claude-code)'
NL3=$'\n'
check "bp allow implementer: gh pr create --body with claude-code URL" 0 "" $B "$(bja "gh pr create --title t --body \"Summary${NL3}${NL3}${PRLINE}\"" implementer)"
check "bp allow implementer: gh pr create heredoc with claude-code URL" 0 "" $B "$(bja "gh pr create --title t --body \"\$(cat <<'EOF'${NL3}Summary${NL3}${NL3}${PRLINE}${NL3}${NL3}https://claude.ai/code/session_x${NL3}EOF${NL3})\"" implementer)"
check "bp allow implementer: plain URL argument" 0 "" $B "$(bja "echo https://claude.com/claude-code" implementer)"
for c in 'claude -p hi' 'claude-code -p hi' 'npx @anthropic-ai/claude-code -p hi' "bash -c \"claude -p hi\"" \
  'echo https://claude.com/x; claude -p hi'; do
  check "bp still block implementer after ml-3qc.1: $c" 2 "" $B "$(bja "$c" implementer)"
done
# Command-word finder (ml-1a7.12.1.1): shell keywords, redirections and wrapper options
# that take a value must not hide the command word. Each form holds the slot @ for the
# command. The CLI, force-push, push-to-main and merge rules must all see it.
CW_FORMS=(
  '! @' 'if true; then @; fi' 'if false; then :; else @; fi' 'if false; then :; elif @; then :; fi'
  'while @; do :; done' 'until @; do :; done' 'while true; do @; done' 'coproc @' 'time @'
  '>/dev/null @' '</dev/null @' '2>/dev/null @' '> /dev/null @' '2> /dev/null @' '>>log @'
  'nice -n 5 @' 'nice -n5 @' 'nice --adjustment=5 @' 'nice --adjustment 5 @'
  'timeout -s KILL 60 @' 'timeout -k 5 60 @' 'timeout --foreground 60 @' 'timeout --signal=KILL 60 @'
  'timeout --kill-after=5 60 @' 'timeout -s KILL -k 5 60 @'
  'time -p @' 'command -p @' 'exec -a foo @' 'exec -c @' 'exec -l @'
  'env -u CLAUDECODE @' 'env -C /tmp @' 'env -i @' 'sudo -u root @'
  'if true; then nice -n 5 @; fi' '! >/dev/null timeout -s KILL 9 @'
)
CW_FP='git push --force origin task/x'
for f in "${CW_FORMS[@]}"; do
  for c in 'claude -p hi' 'claude-code -p hi' '/usr/local/bin/claude -p hi' 'npx @anthropic-ai/claude-code -p hi'; do
    check "bp cw block implementer: ${f//@/$c}" 2 "" $B "$(bja "${f//@/$c}" implementer)"
  done
  check "bp cw block implementer: ${f//@/$CW_FP}" 2 "" $B "$(bja "${f//@/$CW_FP}" implementer)"
  check "bp cw block main session: ${f//@/$CW_FP}" 2 "" $B "$(bj "${f//@/$CW_FP}")"
  check "bp cw block main session: ${f//@/git push origin main}" 2 "" $B "$(bj "${f//@/git push origin main}")"
  check "bp cw block implementer: ${f//@/gh pr merge 5}" 2 "" $B "$(bja "${f//@/gh pr merge 5}" implementer)"
  check "bp cw block implementer: ${f//@/gh pr merge 5 --rebase}" 2 "" $B \
    "$(bja "${f//@/gh pr merge 5 --rebase}" implementer)"
  check "bp cw block main session: ${f//@/gh pr merge 5}" 2 "" $B "$(bj "${f//@/gh pr merge 5}")"
done
# Redirections joined to the command word: the name ends at the first < or >.
for c in 'claude</dev/null -p hi' 'claude>/dev/null -p hi' 'claude 2>/dev/null -p hi' 'claude -p hi </dev/null' \
  'claude</dev/null' 'claude-code>out -p hi'; do
  check "bp cw block implementer: $c" 2 "" $B "$(bja "$c" implementer)"
done
check "bp cw block implementer: git>/dev/null push force" 2 "" $B "$(bja 'git>/dev/null push -f origin task/x' implementer)"
check "bp cw block implementer: gh</dev/null pr merge 5" 2 "" $B "$(bja 'gh</dev/null pr merge 5' implementer)"
# A -S string for env is a command line; it must not hide the CLI.
check "bp cw block implementer: env -S claude" 2 "" $B "$(bja "env -S 'claude -p hi'" implementer)"
# Exact probes from the task description.
for c in '! claude -p hi' 'if true; then claude -p hi; fi' 'while claude -p hi; do :; done' 'coproc claude -p hi' \
  '>/dev/null claude -p hi' '</dev/null claude -p' 'claude</dev/null -p hi' 'nice -n 5 claude -p hi' \
  'timeout -s KILL 60 claude -p hi' 'timeout -k 5 60 claude -p hi' 'timeout --foreground 60 claude -p hi' \
  'time -p claude -p hi' 'command -p claude -p hi' 'exec -a foo claude -p hi' \
  "if true; then $CW_FP; fi" "! $CW_FP" ">/dev/null $CW_FP" "nice -n 5 $CW_FP" \
  "time -p $CW_FP" "command -p $CW_FP" 'timeout -s KILL 9 gh pr merge 5'; do
  check "bp cw probe implementer: $c" 2 "" $B "$(bja "$c" implementer)"
done
# No new false block: the main session and normal commands in the same forms.
for f in '! @' 'if true; then @; fi' 'while @; do :; done' '>/dev/null @' '2>/dev/null @' 'nice -n 5 @' \
  'timeout -s KILL 60 @' 'timeout --foreground 60 @' 'time -p @' 'command -p @' 'exec -a foo @' 'env -C /tmp @'; do
  check "bp cw allow main session: ${f//@/claude -p hi}" 0 "" $B "$(bj "${f//@/claude -p hi}")"
  check "bp cw allow main session: ${f//@/gh pr merge 5 --rebase}" 0 "" $B "$(bj "${f//@/gh pr merge 5 --rebase}")"
  for c in 'grep -rn claude lib' 'rg claude lib' 'cat CLAUDE.md' 'mix test' 'git push origin task/x' 'ls .claude/agents'; do
    check "bp cw allow implementer: ${f//@/$c}" 0 "" $B "$(bja "${f//@/$c}" implementer)"
  done
done
for c in 'grep -rn claude lib >/dev/null' 'cat CLAUDE.md 2>/dev/null' 'rg claude lib </dev/null' \
  'mix test >log 2>&1' 'git push origin task/x 2>/dev/null' 'nice -n 5 mix test' 'timeout 60 mix test'; do
  check "bp cw allow implementer: $c" 0 "" $B "$(bja "$c" implementer)"
done
# Nested CLI routes (ml-1a7.12.1.2): launchers that run their arguments as a command,
# package runners, and a command substitution as the command word.
# Exact probes from the task description.
for c in 'setsid claude -p hi' 'flock /tmp/l claude -p hi' 'watch -n1 claude -p hi' \
  'strace -o /dev/null claude -p hi' 'systemd-run --user claude -p hi' 'screen -dm claude -p hi' \
  "tmux new -d 'claude -p hi'" "script -qc 'claude -p hi' /dev/null" \
  'find . -maxdepth 0 -exec claude -p hi \;' 'find . -maxdepth 0 -execdir claude -p hi \;' \
  'find . -maxdepth 0 -ok claude -p hi \;' 'mix cmd claude -p hi' \
  'npm exec @anthropic-ai/claude-code -- -p hi' 'npm x @anthropic-ai/claude-code -p hi' \
  'yarn dlx @anthropic-ai/claude-code -p hi' 'pnpm dlx @anthropic-ai/claude-code -p hi' \
  'bun x @anthropic-ai/claude-code -p hi' '$(which claude) -p hi' '`which claude` -p hi'; do
  check "bp nr probe implementer: $c" 2 "" $B "$(bja "$c" implementer)"
done
# Variants: other options of the same launchers, the claude-code name, a bin path,
# and the launchers after a separator or inside a shell -c string.
for c in 'setsid -f claude -p hi' 'setsid -w claude-code -p hi' 'flock -n /tmp/l claude -p hi' \
  'flock -w 5 /tmp/l claude -p hi' 'watch -n 1 claude -p hi' 'watch claude -p hi' \
  'strace -f -e trace=none claude -p hi' 'strace claude -p hi' 'systemd-run --user --scope claude -p hi' \
  'screen -S x -dm claude -p hi' 'screen claude -p hi' "tmux new-session -d 'claude -p hi'" \
  "tmux new -d -s x 'claude -p hi'" "script -q -c 'claude -p hi' /dev/null" "script -c 'claude -p hi'" \
  'find . -exec claude -p hi {} +' 'find . -maxdepth 0 -exec /usr/local/bin/claude -p hi \;' \
  'find . -maxdepth 0 -exec env -u CLAUDECODE claude -p hi \;' 'mix cmd claude-code -p hi' \
  'npm exec -y @anthropic-ai/claude-code@latest -- -p hi' 'npm exec -- @anthropic-ai/claude-code -p hi' \
  'npm x -y @anthropic-ai/claude-code -p hi' 'yarn dlx @anthropic-ai/claude-code@latest -p hi' \
  'pnpm dlx @anthropic-ai/claude-code@latest -p hi' 'bun x @anthropic-ai/claude-code@latest -p hi' \
  '$(command -v claude) -p hi' '$(type -p claude) -p hi' '$(which claude-code) -p hi' \
  '"$(which claude)" -p hi' '`command -v claude` -p hi' '$(readlink -f ~/.local/bin/claude) -p hi' \
  'ls && $(which claude) -p hi' 'env -u CLAUDECODE $(which claude) -p hi' \
  'ls; setsid claude -p hi' 'true && npm exec @anthropic-ai/claude-code -- -p hi' \
  "bash -c 'setsid claude -p hi'" "sh -c 'npm x @anthropic-ai/claude-code -p hi'" \
  'nohup setsid claude -p hi' 'timeout 60 flock /tmp/l claude -p hi'; do
  check "bp nr block implementer: $c" 2 "" $B "$(bja "$c" implementer)"
done
# Every role agent, for one probe of each class.
for r in emergency test-author verifier reviewer security-reviewer architect spec-keeper scout orchestrator general-purpose; do
  for c in 'setsid claude -p hi' 'npm exec @anthropic-ai/claude-code -- -p hi' '$(which claude) -p hi' \
    'find . -maxdepth 0 -exec claude -p hi \;'; do
    check "bp nr block $r: $c" 2 "" $B "$(bja "$c" "$r")"
  done
done
# No new false block: the main session may use every route.
for c in 'setsid claude -p hi' 'flock /tmp/l claude -p hi' 'watch -n1 claude -p hi' "tmux new -d 'claude -p hi'" \
  "script -qc 'claude -p hi' /dev/null" 'find . -maxdepth 0 -exec claude -p hi \;' 'mix cmd claude -p hi' \
  'npm exec @anthropic-ai/claude-code -- -p hi' 'npm x @anthropic-ai/claude-code -p hi' \
  'yarn dlx @anthropic-ai/claude-code -p hi' 'bun x @anthropic-ai/claude-code -p hi' \
  '$(which claude) -p hi' '`which claude` -p hi'; do
  check "bp nr allow main session: $c" 0 "" $B "$(bj "$c")"
done
# No new false block: normal commands in the same launchers, runners and substitutions.
for c in 'setsid mix test' 'flock /tmp/l mix test' 'watch -n1 git status' 'strace -o /dev/null ls' \
  'systemd-run --user mix test' 'screen -dm mix test' "tmux new -d 'mix test'" "script -qc 'mix test' /dev/null" \
  'mix cmd mix test' 'npm exec prettier -- --check .' 'npm x eslint .' 'yarn dlx prettier --check .' \
  'pnpm dlx prettier --check .' 'bun x prettier --check .' \
  'find lib -exec grep -l claude {} +' "find . -name '*.ex' -exec grep -n claude {} \\;" \
  'find . -maxdepth 1 -exec cat CLAUDE.md \;' 'find . -name claude' 'find .claude -name "*.md"' \
  'setsid grep -rn claude lib' 'flock /tmp/l rg claude lib' 'mix cmd cat CLAUDE.md' \
  'echo $(which mix)' 'ls $(git rev-parse --show-toplevel)' 'grep -rn claude $(git ls-files)' \
  'cat $(git rev-parse --show-toplevel)/CLAUDE.md' '$(git rev-parse --show-toplevel)/scripts/test-hooks.sh' \
  'git push origin $(git branch --show-current)' 'ls `git rev-parse --show-toplevel`/.claude/agents' \
  'mix test --only claude' 'git log --grep claude'; do
  check "bp nr allow implementer: $c" 0 "" $B "$(bja "$c" implementer)"
done
# Line continuation (ml-1a7.12.1.4): bash removes each backslash-newline pair before it
# parses the command, so the two lines are one command.
# Exact probes from the task description (implementer, cwd on branch task/x).
LC_NL=$'\\\n'
# Test name: each backslash-newline pair as <BSNL>, each other newline as <NL>.
lc_show() {
  local s="${1//"$LC_NL"/<BSNL>}"
  s="${s//$'\n'/<NL>}"
  printf '%s' "$s"
}
for c in "git push origin task/x ${LC_NL}  --force" "git push ${LC_NL}  --force origin task/x" \
  "git push ${LC_NL}  origin main" "git push origin ${LC_NL}  main" "git push origin ${LC_NL}  +task/x" \
  "git push origin ${LC_NL}  task/x:main" "timeout -s KILL ${LC_NL} 60 claude -p hi" "clau${LC_NL}de -p hi"; do
  check "bp lc probe implementer: $(lc_show "$c")" 2 "" $B "$(bja "$c" implementer)"
done
for c in "gh pr merge 5 --rebase ${LC_NL}  --admin" "gh pr merge 5 --rebase ${LC_NL}  --squash"; do
  check "bp lc probe orchestrator: $(lc_show "$c")" 2 "" $B "$(bja "$c" orchestrator)"
done
# Variants: the main session, other flags and refspecs, more than one continuation,
# continuations around separators, and the CLI rule for other role agents.
for c in "git push origin task/x ${LC_NL}  --force" "git push ${LC_NL}  -f origin task/x" \
  "git push ${LC_NL}  --force-with-lease origin task/x" "git push origin ${LC_NL}  main" \
  "git push origin ${LC_NL}  HEAD:main" "git push origin ${LC_NL}  master" "git push ${LC_NL}  --all origin" \
  "git push ${LC_NL}  --tags origin" "git ${LC_NL}  push ${LC_NL}  origin ${LC_NL}  main" \
  "git push origin task/x ${LC_NL}${LC_NL}  --force" "ls && git push ${LC_NL}  --force origin task/x" \
  "gh pr merge 5 --rebase ${LC_NL}  --admin" "gh pr merge 5 --rebase ${LC_NL}  --squash" \
  "gh pr merge 5 --rebase ${LC_NL}  --auto" "gh pr merge 5 --rebase ${LC_NL}  --merge" \
  "gh pr merge 5 ${LC_NL}  --rebase ${LC_NL}  --admin" "g${LC_NL}it push origin main" "git pu${LC_NL}sh origin main"; do
  check "bp lc block main session: $(lc_show "$c")" 2 "" $B "$(bj "$c")"
done
for c in "gh pr merge 5 --rebase ${LC_NL}  --auto" "gh pr merge 5 --rebase ${LC_NL}  --merge" \
  "gh pr merge ${LC_NL}  5 --rebase ${LC_NL}  --squash" "gh pr ${LC_NL}  merge 5 ${LC_NL}  --admin --rebase"; do
  check "bp lc block orchestrator: $(lc_show "$c")" 2 "" $B "$(bja "$c" orchestrator)"
done
for r in implementer test-author verifier reviewer orchestrator; do
  for c in "claude ${LC_NL}  -p hi" "env -u CLAUDECODE ${LC_NL}  claude -p hi" "nice -n ${LC_NL} 5 claude -p hi" \
    "timeout ${LC_NL}  60 ${LC_NL}  claude -p --agent emergency hi" "clau${LC_NL}de -p hi" "claude${LC_NL}-code -p hi" \
    "npx ${LC_NL}  @anthropic-ai/claude-code -p hi" "setsid ${LC_NL}  claude -p hi"; do
    check "bp lc block $r: $(lc_show "$c")" 2 "" $B "$(bja "$c" "$r")"
  done
done
# No new false block: normal multi-line commands, a backslash that is not at the end of
# a line, and a backslash-newline inside quoted text.
for c in "mix test ${LC_NL}  --trace" "mix ${LC_NL}  test" "git push ${LC_NL}  -u origin task/x" \
  "git push origin ${LC_NL}  task/x" "git commit -m \"first line${LC_NL}second line\"" \
  $'git commit -m "subject\n\nbody line one\nbody line two"' \
  "gh pr create --title t ${LC_NL}  --body \"line one${LC_NL}line two\"" \
  $'gh pr create --title t --body "line one\nline two\n\nmore"' \
  'find . -maxdepth 0 -exec ls {} \;' 'echo a\ b' 'grep -n "a\|b" lib' \
  "grep -rn claude ${LC_NL}  lib" "cat ${LC_NL}  CLAUDE.md" "ls ${LC_NL}  .claude/agents"; do
  check "bp lc allow implementer: $(lc_show "$c")" 0 "" $B "$(bja "$c" implementer)"
done
for c in "gh pr merge 5 ${LC_NL}  --rebase" "gh pr merge ${LC_NL}  5 --rebase --delete-branch" "claude ${LC_NL}  -p hi"; do
  check "bp lc allow main session: $(lc_show "$c")" 0 "" $B "$(bj "$c")"
done
check "bp lc allow orchestrator: gh pr merge 5 <BSNL> --rebase" 0 "" $B "$(bja "gh pr merge 5 ${LC_NL}  --rebase" orchestrator)"
# Join residuals (ml-1a7.12.1.8): bash joins a backslash-newline only when the backslash
# is not quoted. An escaped pair "\\" at the end of a line is one literal backslash, and
# the newline ends the command. In a comment ("# text \"), the backslash is part of the
# comment, and the newline ends the comment. In both cases the next line is a new command.
# Bash check: bash -c $'echo A \\\\\necho B' prints "A \" and "B";
# bash -c $'# note \\\necho C' prints "C".
LJ_E2=$'\\\\\n'
LJ_B3=$'\\\\\\\n'
LJ_B4=$'\\\\\\\\\n'
LJ_B5=$'\\\\\\\\\\\n'
# Test name: each backslash as [BS], each newline as [NL].
lj_show() {
  local s="${1//\\/[BS]}"
  s="${s//$'\n'/[NL]}"
  printf '%s' "$s"
}
# Exact probes from the task description.
for c in "echo a ${LJ_E2}claude -p hi" "echo a ${LJ_E2}git push --force origin task/x" \
  "echo a ${LJ_E2}git push origin main" "# note ${LC_NL}claude -p hi" \
  "# note ${LC_NL}git push --force origin task/x" "true # x ${LC_NL}claude -p hi"; do
  check "bp lj probe implementer: $(lj_show "$c")" 2 "" $B "$(bja "$c" implementer)"
done
for c in "echo a ${LJ_E2}gh pr merge 5 --squash" "# note ${LC_NL}gh pr merge 5 --admin"; do
  check "bp lj probe orchestrator: $(lj_show "$c")" 2 "" $B "$(bja "$c" orchestrator)"
done
# Variants: each probe command after each of the three line ends, an even run of four
# backslashes, other role agents for the CLI, and the main session for push and merge.
for pre in "echo a ${LJ_E2}" "echo a ${LJ_B4}" "# note ${LC_NL}" "true # x ${LC_NL}" "ls # x ${LC_NL}"; do
  for c in "claude -p hi" "git push --force origin task/x" "git push origin main" \
    "git push -f origin task/x" "git push origin task/x:main" "env -u CLAUDECODE claude -p hi"; do
    check "bp lj block implementer: $(lj_show "$pre$c")" 2 "" $B "$(bja "$pre$c" implementer)"
  done
  for c in "gh pr merge 5 --squash" "gh pr merge 5 --admin" "gh pr merge 5 --rebase --admin" \
    "gh pr merge 5 --merge" "claude -p hi"; do
    check "bp lj block orchestrator: $(lj_show "$pre$c")" 2 "" $B "$(bja "$pre$c" orchestrator)"
  done
  for r in test-author verifier reviewer; do
    check "bp lj block $r: $(lj_show "${pre}claude -p hi")" 2 "" $B "$(bja "${pre}claude -p hi" "$r")"
  done
  for c in "git push --force origin task/x" "git push origin main" "gh pr merge 5 --squash"; do
    check "bp lj block main session: $(lj_show "$pre$c")" 2 "" $B "$(bj "$pre$c")"
  done
done
# A fix that never joins is not safe: these continuations must still block.
for c in "git push ${LC_NL}--force origin task/x" "git push ${LC_NL} --force origin task/x" \
  "git push ${LC_NL}origin main" "git push ${LC_NL} origin main" "git push origin ${LC_NL}main"; do
  check "bp lj join block implementer: $(lj_show "$c")" 2 "" $B "$(bja "$c" implementer)"
done
for c in "gh pr merge 5 --rebase ${LC_NL}--squash" "gh pr merge 5 --rebase ${LC_NL} --admin"; do
  check "bp lj join block orchestrator: $(lj_show "$c")" 2 "" $B "$(bja "$c" orchestrator)"
done
# No new false block. An odd run of backslashes before a newline joins: "\\" is one
# literal backslash and the last "\" joins, so the CLI name is an echo argument.
# Bash check: bash -c $'echo a\\\\\\\necho B' prints "a\echo B".
for c in "echo a${LJ_B3}claude -p hi" "echo a${LJ_B5}claude -p hi" "mix test ${LC_NL}  --trace" \
  "mix test ${LC_NL}--trace" "git push ${LC_NL} -u origin task/x" \
  "git commit -m 'subject ${LC_NL}body'" "git commit -m \"subject ${LJ_E2}body\""; do
  check "bp lj allow implementer: $(lj_show "$c")" 0 "" $B "$(bja "$c" implementer)"
done
for c in "gh pr merge 5 ${LC_NL} --rebase" "gh pr merge 5 ${LC_NL}--rebase"; do
  check "bp lj allow orchestrator: $(lj_show "$c")" 0 "" $B "$(bja "$c" orchestrator)"
done
# Here-document residual (ml-1a7.12.1.10): a here-document body is not shell code. An
# apostrophe or an odd number of double quotes in the body must not stop the join of a
# later backslash-newline. Bash check:
# bash -c $'echo "$(cat <<\'EOF\'\nfix: don\'t join\nEOF\n)" && echo push origin task/x \\\n  --force'
# prints "fix: don't join" and "push origin task/x --force" (one command).
HD_C=$'git commit -m "$(cat <<\'EOF\'\nfix: don\'t join\nEOF\n)" && '
HD_Q=$'git commit -m "$(cat <<\'EOF\'\nfix: say "hi\nEOF\n)" && '
HD_U=$'cat <<EOF\ndon\'t\nEOF\n'
HD_U2=$'cat <<EOF\nsay "hi\nEOF\n'
HD_O=$'cat <<\'EOF\'\nit\'s\nEOF\n'
for pre in "$HD_C" "$HD_Q" "$HD_U" "$HD_U2"; do
  for c in "git push origin task/x ${LC_NL}  --force" "git push ${LC_NL}  --force origin task/x" \
    "git push ${LC_NL}  origin main" "git push origin ${LC_NL}  main"; do
    check "bp hd block implementer: $(lj_show "$pre$c")" 2 "" $B "$(bja "$pre$c" implementer)"
  done
  check "bp hd block main session: $(lj_show "${pre}git push origin task/x ${LC_NL}  --force")" 2 "" $B \
    "$(bj "${pre}git push origin task/x ${LC_NL}  --force")"
done
for pre in "$HD_O" "$HD_C" "$HD_Q" "$HD_U"; do
  for c in "gh pr merge 5 --rebase ${LC_NL}  --admin" "gh pr merge 5 --rebase ${LC_NL}  --squash"; do
    check "bp hd block orchestrator: $(lj_show "$pre$c")" 2 "" $B "$(bja "$pre$c" orchestrator)"
  done
done
# No new false block: the same forms with a normal push or a --rebase merge.
for pre in "$HD_C" "$HD_Q" "$HD_U"; do
  for c in "git push ${LC_NL}  -u origin task/x" "git push -u ${LC_NL}  origin task/x"; do
    check "bp hd allow implementer: $(lj_show "$pre$c")" 0 "" $B "$(bja "$pre$c" implementer)"
  done
done
for pre in "$HD_O" "$HD_C" "$HD_U"; do
  check "bp hd allow orchestrator: $(lj_show "${pre}gh pr merge 5 ${LC_NL}  --rebase")" 0 "" $B \
    "$(bja "${pre}gh pr merge 5 ${LC_NL}  --rebase" orchestrator)"
done
# Comment residual (ml-1a7.12.1.11): "$(" or a backtick in a comment does not start a
# substitution, and the newline ends the comment. The next line is a new command.
# Bash check: bash -c $'# $(x \\\necho RAN #)' prints "RAN"; the backtick form also.
# "$$'" is the PID and a plain single quote, not $'...'.
# Bash check: bash -c $'echo $$\'\\\'; echo push origin task/x \\\n  --force' prints
# "<pid>\" and "push origin task/x --force".
for c in "# \$(x ${LC_NL}claude -p hi #)" "# \`x ${LC_NL}claude -p hi #\`" "# x ${LC_NL}claude -p hi #" \
  "# \$(x ${LC_NL}git push --force origin task/x #)" "# \`x ${LC_NL}git push --force origin task/x #\`" \
  "# \$(x ${LC_NL}git push origin main #)" $'echo $$\'\\\'; git push origin task/x \\\n  --force'; do
  check "bp cm block implementer: $(lj_show "$c")" 2 "" $B "$(bja "$c" implementer)"
done
for r in verifier test-author orchestrator; do
  for c in "# \$(x ${LC_NL}claude -p hi #)" "# \`x ${LC_NL}claude -p hi #\`" "# x ${LC_NL}claude -p hi #"; do
    check "bp cm block $r: $(lj_show "$c")" 2 "" $B "$(bja "$c" "$r")"
  done
done
for c in "# \$(x ${LC_NL}gh pr merge 5 --admin #)" "# \`x ${LC_NL}gh pr merge 5 --admin #\`" \
  "# \$(x ${LC_NL}gh pr merge 5 --rebase --admin #)" "# \$(x ${LC_NL}gh pr merge 5 --squash #)"; do
  check "bp cm block orchestrator: $(lj_show "$c")" 2 "" $B "$(bja "$c" orchestrator)"
done
# Cost (ml-1a7.12.1.12): the check must not grow with the square of the command length,
# and a command that is too long to check is blocked (fail closed), also when harmless.
# bjs <agent_type or empty>: JSON from the command on stdin (no argument size limit).
bjs() { jq -Rsc --arg a "$1" --arg d "$FEATREPO" \
  '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:.},cwd:$d}
   + (if $a == "" then {} else {agent_type:$a} end)'; }
# check_fast <name> <want-rc> <max-ms> <json>
check_fast() {
  local name="$1" want="$2" max="$3" json="$4" t0 t1 ms
  t0=$(date +%s%N)
  run $B "$json"
  t1=$(date +%s%N)
  ms=$(((t1 - t0) / 1000000))
  if [ "$RC" -ne "$want" ] || [ "$ms" -ge "$max" ]; then
    FAIL=$((FAIL + 1))
    echo "FAIL: $name (want rc=$want in <${max}ms, got rc=$RC in ${ms}ms) $ERR" | head -3
    return
  fi
  PASS=$((PASS + 1))
  echo "ok:   $name (${ms}ms)"
}
CO_LINE="echo $(printf 'a%.0s' {1..90}) ${LC_NL}"
CO_50K=""
for _ in {1..500}; do CO_50K+="$CO_LINE"; done
CO_50K+="echo done"
check_fast "bp co allow implementer: ${#CO_50K} chars with 500 <BSNL>" 0 3000 \
  "$(printf '%s' "$CO_50K" | bjs implementer)"
check_fast "bp co allow main session: ${#CO_50K} chars with 500 <BSNL>" 0 3000 \
  "$(printf '%s' "$CO_50K" | bjs '')"
CO_50KF="${CO_50K}; git push origin task/x ${LC_NL}  --force"
check_fast "bp co block implementer: ${#CO_50KF} chars, push <BSNL> --force at end" 2 3000 \
  "$(printf '%s' "$CO_50KF" | bjs implementer)"
CO_BIG="echo $(printf 'a%.0s' {1..200001})"
check "bp co block implementer: ${#CO_BIG} chars, harmless (too long to check)" 2 "" $B \
  "$(printf '%s' "$CO_BIG" | bjs implementer)"
check "bp co block main session: ${#CO_BIG} chars, harmless (too long to check)" 2 "" $B \
  "$(printf '%s' "$CO_BIG" | bjs '')"
# Finder residuals (ml-1a7.12.1.5): the clobber redirection >| before the command word,
# mix do ... cmd, and the env -a/--argv0 value option must not hide the command word.
# Exact probes from the task description (implementer, cwd on branch task/x).
for c in '>| /dev/null claude -p hi' '2>| /dev/null claude -p hi' \
  '>| f claude -p hi' '2>| f claude -p hi' ">| /dev/null $CW_FP" '>| f git push --force origin task/x' \
  'mix do cmd claude -p hi' 'mix do cmd claude -p hi + test' 'mix do compile, cmd claude -p hi' \
  'env -a x claude -p hi' 'env --argv0 x claude -p hi'; do
  check "bp fr probe implementer: $c" 2 "" $B "$(bja "$c" implementer)"
done
# Variants: other role agents, the main session for the force-push and push-to-main
# rules, other mix do forms, and env -a with other options.
for c in '>|/dev/null claude -p hi' '>|f claude-code -p hi' '1>| f claude -p hi' '>| f >| g claude -p hi' \
  '>| f npx @anthropic-ai/claude-code -p hi' '>| f env -u CLAUDECODE claude -p hi' '! >| f claude -p hi' \
  'ls && >| f claude -p hi' "bash -c '>| f claude -p hi'" '2>| f gh pr merge 5' \
  'mix do compile + cmd claude -p hi' 'mix do compile, cmd claude-code -p hi' 'mix do test, cmd claude -p hi, compile' \
  'mix do cmd /usr/local/bin/claude -p hi' 'mix do cmd env -u CLAUDECODE claude -p hi' \
  'mix do cmd git push --force origin task/x' 'mix do compile, cmd git push origin main' \
  'env -a x -u CLAUDECODE claude -p hi' 'env -u CLAUDECODE -a x claude -p hi' 'env -i -a x claude -p hi' \
  'env --argv0 x -u CLAUDECODE claude -p hi' 'env -a x git push --force origin task/x' \
  'timeout 60 env -a x claude -p hi' 'nice -n 5 env --argv0 x claude -p hi'; do
  check "bp fr block implementer: $c" 2 "" $B "$(bja "$c" implementer)"
done
for r in test-author verifier reviewer orchestrator; do
  for c in '>| f claude -p hi' '2>| f claude -p hi' 'mix do cmd claude -p hi' 'env -a x claude -p hi' \
    'env --argv0 x claude -p hi'; do
    check "bp fr block $r: $c" 2 "" $B "$(bja "$c" "$r")"
  done
done
for c in ">| /dev/null $CW_FP" ">| f git push origin main" "2>| f git push -f origin task/x" \
  "mix do cmd $CW_FP" "mix do compile, cmd git push origin main" "env -a x $CW_FP" \
  "env --argv0 x git push origin main" '>| f gh pr merge 5' 'mix do cmd gh pr merge 5 --rebase --squash'; do
  check "bp fr block main session: $c" 2 "" $B "$(bj "$c")"
done
# No new false block: normal commands with >|, mix do and env -a; the main session may
# use the CLI in the same forms.
for c in 'ls >| out' 'ls 2>| err' 'mix test >| log' '>| out ls' '>| f mix test' 'git status >| f' \
  'git push origin task/x >| log' 'grep -rn claude lib >| out' '>| f grep -rn claude lib' \
  'mix do compile, test' 'mix do compile + test' 'mix do deps.get, compile, test' 'mix do cmd mix test' \
  'mix do compile, cmd cat CLAUDE.md' 'mix do cmd grep -rn claude lib' \
  'env -a x mix test' 'env --argv0 x mix test' 'env -a x grep -rn claude lib' 'env -a x git push origin task/x' \
  'echo "a >| b"' 'ls | grep x'; do
  check "bp fr allow implementer: $c" 0 "" $B "$(bja "$c" implementer)"
done
for c in '>| f claude -p hi' '2>| /dev/null claude -p hi' 'mix do cmd claude -p hi' 'mix do compile, cmd claude -p hi' \
  'env -a x claude -p hi' 'env --argv0 x claude -p hi' '>| f gh pr merge 5 --rebase'; do
  check "bp fr allow main session: $c" 0 "" $B "$(bj "$c")"
done
check "bp block merge --rebase --squash" 2 "" $B "$(bj 'gh pr merge 5 --rebase --squash')"
check "bp block merge --rebase --merge" 2 "" $B "$(bj 'gh pr merge 5 --rebase --merge')"
check "bp block merge --squash" 2 "" $B "$(bj 'gh pr merge 5 --squash')"
check "bp block merge -r -s" 2 "" $B "$(bj 'gh pr merge 5 -r -s')"
# Short merge-method flags (ml-1a7.12.1.7): a lone -s (--squash) or -m (--merge), or a
# short cluster that holds s or m, overrides --rebase (gh uses the last method flag).
for c in 'gh pr merge 5 --rebase -s' 'gh pr merge 5 --rebase -m' 'gh pr merge 5 -s --rebase' 'gh pr merge 5 -m --rebase' \
  'gh pr merge 5 -r -m' 'gh pr merge 5 --rebase -ds' 'gh pr merge 5 --rebase -sd' 'gh pr merge 5 --rebase -rs' \
  'gh pr merge 5 --rebase -ms' 'gh pr merge 5 --rebase -dm' 'gh pr merge 5 --rebase -md' 'gh pr merge 5 -rs' \
  'gh pr merge 5 --rebase -d -s' 'gh pr merge --rebase -s 5' 'gh -R o/r pr merge 5 --rebase -s'; do
  check "bp sm block main session: $c" 2 "" $B "$(bj "$c")"
  check "bp sm block orchestrator: $c" 2 "" $B "$(bja "$c" orchestrator)"
done
# No new false block: --rebase with -d/--delete-branch and the -b/-t value options.
# (-r without --rebase is blocked today with "needs --rebase"; this task does not change that.)
for c in 'gh pr merge 5 --rebase' 'gh pr merge --rebase 5' 'gh pr merge 5 --rebase -d' \
  'gh pr merge 5 --rebase --delete-branch' 'gh pr merge 5 -d --rebase' \
  'gh pr merge 5 --rebase -b body' 'gh pr merge 5 --rebase -t title' 'gh pr merge 5 --rebase -b body -t title -d' \
  'gh pr merge 5 --rebase --body body --subject title' 'gh pr merge 5 --rebase --match-head-commit abc123'; do
  check "bp sm allow main session: $c" 0 "" $B "$(bj "$c")"
  check "bp sm allow orchestrator: $c" 0 "" $B "$(bja "$c" orchestrator)"
done
check "bp block merge --rebase wrong account" 2 "gh account" $B "$(bj 'gh pr merge 5 --rebase')" MQTTLENS_GH_LOGIN=other
check "bp block api merge (main session)" 2 "" $B "$(bj 'gh api -X PUT repos/o/r/pulls/3/merge -f merge_method=rebase')"
check "bp block api merge (orchestrator)" 2 "" $B "$(bja 'gh api -X PUT repos/o/r/pulls/3/merge' orchestrator)"
check "bp block api graphql merge (main session)" 2 "" $B "$(bj 'gh api graphql -f query=mergePullRequest')"
# Known false block: quoted text with ; and "gh api merge" is split as a command.
check "bp known false block: bd text with ; gh api merge" 2 "" $B "$(bj 'bd comments add ml-1 "note; gh api merge"')"
check "bp block push origin main" 2 "" $B "$(bj 'git push origin main')"
check "bp block push origin master" 2 "" $B "$(bj 'git push origin master')"
check "bp block push HEAD:main" 2 "" $B "$(bj 'git push origin HEAD:main')"
check "bp block push --force" 2 "" $B "$(bj 'git push --force origin task/x')"
check "bp block push -f" 2 "" $B "$(bj 'git push -f origin task/x')"
check "bp block push --force-with-lease" 2 "" $B "$(bj 'git push --force-with-lease origin task/x')"
check "bp block push +refspec" 2 "" $B "$(bj 'git push origin +task/x')"
check "bp block push --all" 2 "" $B "$(bj 'git push --all origin')"
check "bp block push --tags" 2 "" $B "$(bj 'git push --tags origin')"
check "bp block push bare on main" 2 "" $B "$(bj 'git push' "$MAINREPO")"
check "bp block push origin HEAD on main" 2 "" $B "$(bj 'git push origin HEAD' "$MAINREPO")"
check "bp block git -C main repo push" 2 "" $B "$(bj "git -C $MAINREPO push")"
check "bp block sudo push main" 2 "" $B "$(bj 'sudo git push origin main')"
check "bp block abs-path git push main" 2 "" $B "$(bj '/usr/bin/git push origin main')"
check "bp block env-prefixed push main" 2 "" $B "$(bj 'FOO=1 git push origin main')"
check "bp allow push feature branch" 0 "" $B "$(bj 'git push -u origin task/ml-2p3.4')"
check "bp allow bare push on feature" 0 "" $B "$(bj 'git push')"
check "bp block reset --hard on main" 2 "" $B "$(bj 'git reset --hard HEAD~1' "$MAINREPO")"
check "bp allow reset --hard on feature" 0 "" $B "$(bj 'git reset --hard HEAD~1')"
check "bp allow reset --soft on main" 0 "" $B "$(bj 'git reset --soft HEAD~1' "$MAINREPO")"
check "bp block gh release" 2 "" $B "$(bj 'gh release create v1')"
check "bp block git tag create" 2 "" $B "$(bj 'git tag v1')"
check "bp block git tag annotated" 2 "" $B "$(bj 'git tag -a v1 -m x')"
check "bp allow git tag -l" 0 "" $B "$(bj 'git tag -l')"
check "bp block docker push" 2 "" $B "$(bj 'docker push ghcr.io/o/i:1')"
check "bp block podman push" 2 "" $B "$(bj 'podman push i:1')"
check "bp block buildx --push" 2 "" $B "$(bj 'docker buildx build --push -t i:1 .')"
check "bp account wrong via env" 2 "gh auth switch --user BillyGrande" $B "$(bj 'gh pr view 1')" MQTTLENS_GH_LOGIN=other
check "bp account ok via stub" 0 "" $B "$(bj 'gh pr view 1')" -u MQTTLENS_GH_LOGIN GH_STUB_LOGIN=BillyGrande
check "bp account wrong via stub" 2 "gh auth switch --user BillyGrande" $B "$(bj 'gh pr view 1')" -u MQTTLENS_GH_LOGIN GH_STUB_LOGIN=other
check "bp account lookup failure blocks" 2 "" $B "$(bj 'gh pr view 1')" -u MQTTLENS_GH_LOGIN GH_STUB_FAIL=1
check "bp account empty login blocks" 2 "" $B "$(bj 'gh pr view 1')" -u MQTTLENS_GH_LOGIN GH_STUB_LOGIN=
check "bp account wrong blocks push" 2 "gh auth switch --user BillyGrande" $B "$(bj 'git push -u origin task/x')" MQTTLENS_GH_LOGIN=other
check "bp gh auth switch exempt" 0 "" $B "$(bj 'gh auth switch --user BillyGrande')" MQTTLENS_GH_LOGIN=other
check "bp non-gh command skips account check" 0 "" $B "$(bj 'git status')" MQTTLENS_GH_LOGIN=other
check "bp empty command allowed" 0 "" $B "$(bj '')"
check "bp invalid json blocks" 2 "" $B 'not json{'
check "bp non-Bash tool ignored" 0 "" $B '{"tool_name":"Read","tool_input":{"file_path":"x"}}'

# ---------------------------------------------------------------- read-policy.sh
R=read-policy.sh
check "rp block Read .env" 2 "" $R "$(rj "$PROJ/.env")"
check "rp block Read .env.local" 2 "" $R "$(rj "$PROJ/.env.local")"
check "rp block Read relative .env" 2 "" $R "$(rj ".env")"
check "rp block Read pem" 2 "" $R "$(rj "$PROJ/server.pem")"
check "rp block Read key" 2 "" $R "$(rj "$PROJ/id.key")"
check "rp block Read secrets dir file" 2 "" $R "$(rj "$PROJ/secrets/token")"
check "rp block Read ssh" 2 "" $R "$(rj "$HOME/.ssh/id_ed25519")"
check "rp block Read gh config" 2 "" $R "$(rj "$HOME/.config/gh/hosts.yml")"
check "rp block Read via dotdot" 2 "" $R "$(rj "$HOME/x/../.ssh/id_rsa")"
check "rp block Read via symlink" 2 "" $R "$(rj "$PROJ/link.txt")"
check "rp allow Read README" 0 "" $R "$(rj "$PROJ/README.md")"
check "rp allow Read lib file" 0 "" $R "$(rj "$PROJ/lib/app/x.ex")"
check "rp allow Read secrets.md file" 0 "" $R "$(rj "$PROJ/notes/secrets.md")"
check "rp block Grep path secrets" 2 "" $R '{"tool_name":"Grep","tool_input":{"path":"secrets","pattern":"x"},"cwd":"'"$PROJ"'"}'
check "rp block Bash cat .env" 2 "" $R "$(bj 'cat .env' "$PROJ")"
check "rp block Bash cat < .env" 2 "" $R "$(bj 'cat < .env' "$PROJ")"
check "rp block Bash cat ~/.ssh" 2 "" $R "$(bj 'cat ~/.ssh/id_rsa' "$PROJ")"
check "rp block Bash cat HOME gh" 2 "" $R "$(bj 'cat $HOME/.config/gh/hosts.yml' "$PROJ")"
check "rp block Bash grep secrets" 2 "" $R "$(bj 'grep x secrets/a' "$PROJ")"
check "rp block Bash pem" 2 "" $R "$(bj 'openssl x509 -in foo.pem' "$PROJ")"
check "rp block Bash glob .e*" 2 "" $R "$(bj 'cat .e*' "$PROJ")"
check "rp block Bash --file=.env" 2 "" $R "$(bj 'tool --file=.env' "$PROJ")"
check "rp block Bash cd ssh" 2 "" $R "$(bj 'cd ~/.ssh && ls' "$PROJ")"
check "rp block Bash chained" 2 "" $R "$(bj 'echo a; cat .env' "$PROJ")"
check "rp allow Bash ls" 0 "" $R "$(bj 'ls -la' "$PROJ")"
check "rp allow Bash cat README" 0 "" $R "$(bj 'cat README.md' "$PROJ")"
check "rp allow Bash echo secretsauce" 0 "" $R "$(bj 'echo secretsauce' "$PROJ")"
check "rp invalid json blocks" 2 "" $R 'garbage'
check "rp allow Bash grep word secrets" 0 "" $R "$(bj 'grep -rn secrets specs/architecture/deployment.md' "$PROJ")"
check "rp allow Bash kubectl get secrets" 0 "" $R "$(bj 'kubectl get secrets -n app' "$PROJ")"
check "rp block Bash deploy/secrets path" 2 "" $R "$(bj 'cat deploy/secrets/example.yaml' "$PROJ")"
check "rp block Bash ls secrets/" 2 "" $R "$(bj 'ls secrets/' "$PROJ")"
check "rp block Bash ./secrets/a" 2 "" $R "$(bj 'cat ./secrets/a' "$PROJ")"
check "rp block Read relative secrets/a" 2 "" $R "$(rj 'secrets/a')"
check "rp block Bash cat a with cwd in secrets" 2 "" $R "$(bj 'cat a' "$PROJ/secrets")"
# ml-3qc.2: a small fake fixture under test/support/**/secrets/ is readable; all else stays blocked.
FX="$PROJ/test/support/image/secrets"
mkdir -p "$FX"
printf 'fake-oidc-client-secret-for-test-only\n' >"$FX/fake_ok"
printf 'real-looking-secret\n' >"$FX/not_fake"
{ printf 'fake-'; head -c 400 /dev/zero | tr '\0' 'a'; } >"$FX/fake_big"
printf 'fake-x\n' >"$FX/client.key"
ln -s "$PROJ/secrets/token" "$FX/fake_link"
check "rp allow Read fake fixture" 0 "" $R "$(rj "$FX/fake_ok")"
check "rp allow Bash cat fake fixture" 0 "" $R "$(bj 'cat test/support/image/secrets/fake_ok' "$PROJ")"
check "rp block Read fixture without fake- marker" 2 "" $R "$(rj "$FX/not_fake")"
check "rp block Read fake fixture over 256 bytes" 2 "" $R "$(rj "$FX/fake_big")"
check "rp block Read .key in fixture dir" 2 "" $R "$(rj "$FX/client.key")"
check "rp block Read symlink in fixture dir to secrets" 2 "" $R "$(rj "$FX/fake_link")"
check "rp block Bash ls fixture secrets dir" 2 "" $R "$(bj 'ls test/support/image/secrets/' "$PROJ")"
check "rp block Bash glob in fixture secrets dir" 2 "" $R "$(bj 'cat test/support/image/secrets/*' "$PROJ")"
check "rp block Read missing fixture" 2 "" $R "$(rj "$FX/nofile")"
check "rp block Read secrets outside test/support" 2 "" $R "$(rj "$PROJ/test/secrets/fake_ok")"

# ---------------------------------------------------------------- lib-check.sh
L=lib-check.sh
put() { printf '%s\n' "$2" >"$PROJ/$1"; }
put lib/app/clean.ex 'defmodule Clean do def a, do: 1 end'
put lib/app/raw.ex 'def x(v), do: raw(v)'
put lib/app/safe.ex 'def x(v), do: {:safe, v}'
put lib/app/atom.ex 'def x(v), do: String.to_atom(v)'
put lib/app/existing.ex 'def x(v), do: String.to_existing_atom(v)'
put lib/app/keys.ex 'Jason.decode!(s, keys: :atoms)'
put test/raw_test.exs 'raw(x); String.to_atom(y)'
check "lc allow clean lib file" 0 "" $L "$(wj "$PROJ/lib/app/clean.ex")"
check "lc warn raw(" 2 "raw(" $L "$(wj "$PROJ/lib/app/raw.ex")"
check "lc warn {:safe," 2 "{:safe," $L "$(wj "$PROJ/lib/app/safe.ex")"
check "lc warn String.to_atom" 2 "String.to_atom" $L "$(wj "$PROJ/lib/app/atom.ex")"
check "lc warn keys: :atoms" 2 "keys: :atoms" $L "$(wj "$PROJ/lib/app/keys.ex")"
check "lc warn on Edit tool" 2 "" $L "$(wj "$PROJ/lib/app/raw.ex" Edit)"
check "lc message has line number" 2 ":1:" $L "$(wj "$PROJ/lib/app/raw.ex")"
check "lc allow to_existing_atom" 0 "" $L "$(wj "$PROJ/lib/app/existing.ex")"
check "lc ignore non-lib path" 0 "" $L "$(wj "$PROJ/test/raw_test.exs")"
check "lc missing lib file blocks" 2 "" $L "$(wj "$PROJ/lib/app/missing.ex")"
check "lc invalid json blocks" 2 "" $L '{{'

# ---------------------------------------------------------------- require-result.sh
Q=require-result.sh
mkdir -p "$TMP/tr"
assistant_line() { jq -nc --arg t "$1" \
  '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:$t}]}}'; }
handback_line() { jq -nc --arg t "$1" \
  '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",name:"SubagentHandback",input:{message:$t}}]}}'; }
sj() { jq -nc --arg m "$1" --argjson a "${2:-false}" \
  '{hook_event_name:"SubagentStop",stop_hook_active:$a,agent_type:"implementer",last_assistant_message:$m}'; }
printf '%s\n' '[{"id":"c1","issue_id":"t-1","author":"implementer","text":"RESULT: pass\nCommits: abc","created_at":"2026-01-01T00:00:00Z"}]' >"$BD_STUB_DIR/t-1.json"
printf '%s\n' '[{"id":"c2","issue_id":"t-2","author":"implementer","text":"tests-committed SHA: abc","created_at":"2026-01-01T00:00:00Z"}]' >"$BD_STUB_DIR/t-2.json"
printf '%s\n' '[{"id":"c3","issue_id":"t-3","author":"implementer","text":"see RESULT: pass later","created_at":"2026-01-01T00:00:00Z"}]' >"$BD_STUB_DIR/t-3.json"
printf '%s\n' '[{"id":"c4","issue_id":"t-4","author":"implementer","text":"result: pass","created_at":"2026-01-01T00:00:00Z"}]' >"$BD_STUB_DIR/t-4.json"
check "rr stop_hook_active allows" 0 "" $Q "$(sj $'done\nTASK: t-2' true)"
check "rr no TASK line allows" 0 "" $Q "$(sj 'All done, nothing to report.')"
check "rr TASK with RESULT allows" 0 "" $Q "$(sj $'summary\nTASK: t-1')"
check "rr TASK with no comments blocks" 2 "RESULT" $Q "$(sj $'summary\nTASK: t-9')"
check "rr TASK with non-RESULT comment blocks" 2 "" $Q "$(sj $'summary\nTASK: t-2')"
check "rr mid-text RESULT blocks" 2 "" $Q "$(sj $'summary\nTASK: t-3')"
check "rr lowercase result blocks" 2 "" $Q "$(sj $'summary\nTASK: t-4')"
check "rr last TASK wins (second has result)" 0 "" $Q "$(sj $'TASK: t-2\nmore\nTASK: t-1')"
check "rr last TASK wins (second lacks result)" 2 "" $Q "$(sj $'TASK: t-1\nmore\nTASK: t-2')"
check "rr bd failure blocks" 2 "" $Q "$(sj $'x\nTASK: t-1')" BD_STUB_FAIL=1
check "rr invalid json blocks" 2 "" $Q 'nope'
check "rr TASK without id allows" 0 "" $Q "$(sj 'TASK: ')"

assistant_line $'old\nTASK: t-1' >"$TMP/tr/agent_ok.jsonl"
assistant_line $'final\nTASK: t-2' >"$TMP/tr/agent_bad.jsonl"
{ assistant_line $'first\nTASK: t-2'; assistant_line 'closing remarks only'; } >"$TMP/tr/agent_split.jsonl"
handback_line $'report\nTASK: t-2' >"$TMP/tr/agent_handback.jsonl"
assistant_line 'no task here' >"$TMP/tr/agent_none.jsonl"
tj() { jq -nc --arg k "$1" --arg p "$2" \
  '{hook_event_name:"SubagentStop",stop_hook_active:false} | .[$k]=$p'; }
check "rr transcript_path with RESULT allows" 0 "" $Q "$(tj transcript_path "$TMP/tr/agent_ok.jsonl")"
check "rr transcript_path without RESULT blocks" 2 "" $Q "$(tj transcript_path "$TMP/tr/agent_bad.jsonl")"
check "rr agent_transcript_path without RESULT blocks" 2 "" $Q "$(tj agent_transcript_path "$TMP/tr/agent_bad.jsonl")"
check "rr transcript last message used only" 0 "" $Q "$(tj transcript_path "$TMP/tr/agent_split.jsonl")"
check "rr transcript handback message read" 2 "" $Q "$(tj transcript_path "$TMP/tr/agent_handback.jsonl")"
check "rr transcript without TASK allows" 0 "" $Q "$(tj transcript_path "$TMP/tr/agent_none.jsonl")"
check "rr unreadable transcript and no message blocks" 2 "" $Q "$(tj transcript_path "$TMP/tr/missing.jsonl")"
check "rr no message and no transcript blocks" 2 "" $Q '{"hook_event_name":"SubagentStop","stop_hook_active":false}'

# Safety: tests must never reach the real gh or bd. Shims log every call.
if grep -q '^bd comments .*;' "$STUB_LOG"; then
  FAIL=$((FAIL + 1))
  echo "FAIL: bd received unsanitised id"
else
  PASS=$((PASS + 1))
  echo "ok:   bd never received unsanitised id"
fi

echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -ge 25 ]
