#!/usr/bin/env bash
# PreToolUse (Read and Bash) policy hook. Exit 2 blocks the call.
# Input (stdin JSON): tool_name, tool_input.file_path (Read/Edit/Write), tool_input.path
# (Grep/Glob), tool_input.command (Bash), cwd.
#
# Blocks access to: .env*, *.pem, *.key, secrets/**, .ssh/**, .config/gh/**
# (see specs/process/guardrails.md#hooks).
# A path is checked in raw form, with ~ and $HOME expanded, made absolute against cwd,
# and fully resolved (.. and symlinks). A Bash word with glob characters is expanded in
# cwd and each match is checked.
#
# Fail closed: unreadable input blocks.
# Limits: a shell command can build a path at run time (variables, command output).
# This hook sees only the words in the command text. It also blocks harmless mentions,
# for example "git commit -m 'remove .env'".
# shellcheck disable=SC2016,SC2088,SC1003
set -u

block() {
  echo "BLOCKED by read-policy: $*" >&2
  exit 2
}

input="$(cat)"
tool="$(jq -r '.tool_name // ""' <<<"$input" 2>/dev/null)" || block "hook input is not valid JSON"
cwd="$(jq -r '.cwd // ""' <<<"$input" 2>/dev/null)" || block "hook input is not valid JSON"
[ -n "$cwd" ] || cwd="$PWD"
NOSECRETS=0

# True when one path string names a protected file or directory.
match_one() {
  local c="${1%/}" base
  [ -n "$c" ] || return 1
  base="${c##*/}"
  case "$base" in
    .env* | *.pem | *.key) return 0 ;;
  esac
  case "/$c/" in
    */.ssh/* | */.config/gh/*) return 0 ;;
  esac
  if [ "$NOSECRETS" -eq 1 ]; then
    # Bare word: protected only when something follows a secrets component.
    case "/$c" in
      */secrets/?*) return 0 ;;
    esac
  else
    case "/$c/" in
      */secrets/*) return 0 ;;
    esac
  fi
  return 1
}

# Bash mode: a word with "secrets/" in it is a secrets path (also the bare directory).
# A bare word (grep secrets, kubectl get secrets) is protected only when its resolved
# path has a component after a secrets component, for example cat a with cwd in secrets/.
set_nosecrets() {
  NOSECRETS=1
  case "$1" in
    *secrets/*) NOSECRETS=0 ;;
  esac
  return 0
}

# ml-3qc.2: a fake test fixture is not protected. All must be true for the resolved
# path: it is one regular file directly in a secrets/ directory under test/support/,
# its name is not .env*, *.pem or *.key, it is at most 256 bytes, and its content
# starts with "fake-". A symlink is resolved first, so a link to a real secret fails.
# Limit: "git add <dir>" of a directory with a secrets/ path is not checked here.
is_fake_fixture() {
  local p="$1" abs real base head
  case "$p" in
    /*) abs="$p" ;;
    "~"* | '$'*) return 1 ;;
    *) abs="$cwd/$p" ;;
  esac
  real="$(realpath -e -- "$abs" 2>/dev/null)" || return 1
  case "$real" in
    */test/support/*/secrets/*/*) return 1 ;;
    */test/support/*/secrets/?*) ;;
    *) return 1 ;;
  esac
  base="${real##*/}"
  case "$base" in
    .env* | *.pem | *.key) return 1 ;;
  esac
  [ -f "$real" ] && [ ! -L "$real" ] || return 1
  [ "$(wc -c <"$real")" -le 256 ] || return 1
  head="$(head -c 5 -- "$real")"
  [ "$head" = "fake-" ]
}

# True when a path (any form) is protected.
is_protected() {
  local p="$1" e abs real
  [ -n "$p" ] || return 1
  is_fake_fixture "$p" && return 1
  match_one "$p" && return 0
  e="$p"
  case "$e" in
    "~") e="$HOME" ;;
    "~/"*) e="$HOME/${e#\~/}" ;;
    '$HOME') e="$HOME" ;;
    '$HOME/'*) e="$HOME/${e#\$HOME/}" ;;
    '${HOME}/'*) e="$HOME/${e#\$\{HOME\}/}" ;;
  esac
  match_one "$e" && return 0
  case "$e" in
    /*) abs="$e" ;;
    *) abs="$cwd/$e" ;;
  esac
  match_one "$abs" && return 0
  real="$(realpath -m -- "$abs" 2>/dev/null)" || real=""
  [ -n "$real" ] && match_one "$real" && return 0
  return 1
}

case "$tool" in
  Bash)
    cmd="$(jq -r '.tool_input.command // ""' <<<"$input" 2>/dev/null)" || block "hook input is not valid JSON"
    # Turn shell syntax characters into spaces so that each word is one candidate path.
    words="$(printf '%s' "$cmd" | tr -d '\\' | tr ';|&(){}<>=,"'"'"'`' ' ')"
    read -ra toks <<<"$words"
    for t in "${toks[@]}"; do
      [ -n "$t" ] || continue
      set_nosecrets "$t"
      if is_protected "$t"; then
        block "the command names a protected path ($t)"
      fi
      case "$t" in
        *[\*\?\[]*)
          while IFS= read -r m; do
            [ -n "$m" ] || continue
            set_nosecrets "$m"
            if is_protected "$m"; then
              block "the glob $t matches a protected path ($m)"
            fi
          done < <(cd "$cwd" 2>/dev/null && compgen -G "$t")
          ;;
      esac
    done
    ;;
  *)
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      if is_protected "$p"; then
        block "protected path ($p)"
      fi
      case "$p" in
        *[\*\?\[]*)
          while IFS= read -r m; do
            [ -n "$m" ] || continue
            if is_protected "$m"; then
              block "the glob $p matches a protected path ($m)"
            fi
          done < <(cd "$cwd" 2>/dev/null && compgen -G "$p")
          ;;
      esac
    done < <(jq -r '[.tool_input.file_path, .tool_input.path, .tool_input.notebook_path, .tool_input.glob, (if .tool_name == "Glob" then .tool_input.pattern else empty end)] | map(select(type == "string")) | .[]' <<<"$input" 2>/dev/null || echo "")
    ;;
esac
exit 0
