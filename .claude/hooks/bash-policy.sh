#!/usr/bin/env bash
# PreToolUse (Bash) policy hook. All sessions. Exit 2 blocks the call.
# Input (stdin JSON): tool_name, tool_input.command, cwd, agent_type.
#
# Blocks (see specs/process/guardrails.md#hooks):
#   gh pr merge, unless agent_type is absent or "orchestrator" and the args have --rebase
#   and no --admin, --auto, --squash or --merge (the owner's word is a written rule)
#   the API routes to a merge, for every session; gh release; gh alias
#   git push to main/master, force pushes, mass pushes (--all, --mirror, --tags)
#   git reset --hard while on main (or when the branch cannot be read)
#   git tag (create); docker/podman/buildah/nerdctl push
#   the Claude CLI (claude, claude-code, package runners) for role agents (ml-1a7.12.1)
# Before any gh call or git push, the active gh account must be BillyGrande.
# Set MQTTLENS_GH_LOGIN to skip the lookup (tests only).
#
# Fail closed: unreadable input, unknown branch and failed account lookup all block.
# Command-word finder (ml-1a7.12.1.1, ml-1a7.12.1.2): skips shell keywords, assignments,
# redirections and wrappers with their options; follows launchers, find -exec, mix cmd and
# package runners; a command substitution is checked, then stands as one word.
# Limits: a shell string is split on ; & | ( ) { } and backticks, so a quoted text with
# these characters can cause a false block. Variable indirection (git $X), interpreters
# (python, node cli.js) and unknown launchers are not seen (ml-1a7.10.8 class).
set -u

REQUIRED_LOGIN="BillyGrande"

block() {
  echo "BLOCKED by bash-policy: $*" >&2
  exit 2
}

input="$(cat)"
tool="$(jq -r '.tool_name // ""' <<<"$input" 2>/dev/null)" || block "hook input is not valid JSON"
if [ -n "$tool" ] && [ "$tool" != "Bash" ]; then
  exit 0
fi
cmd="$(jq -r '.tool_input.command // ""' <<<"$input" 2>/dev/null)" || block "hook input is not valid JSON"
cwd="$(jq -r '.cwd // ""' <<<"$input" 2>/dev/null)" || block "hook input is not valid JSON"
[ -n "$cwd" ] || cwd="$PWD"
agent="$(jq -r '.agent_type // ""' <<<"$input" 2>/dev/null)" || block "hook input is not valid JSON"
[ -n "$cmd" ] || exit 0

login_checked=0

check_account() {
  [ "$login_checked" -eq 1 ] && return 0
  local login="${MQTTLENS_GH_LOGIN:-}"
  if [ -z "$login" ]; then
    login="$(timeout 15 gh api user -q .login 2>/dev/null)" || login=""
  fi
  if [ "$login" != "$REQUIRED_LOGIN" ]; then
    block "the active gh account is not $REQUIRED_LOGIN. Run: gh auth switch --user $REQUIRED_LOGIN"
  fi
  login_checked=1
}

# Current branch of the repo that a git command targets. Empty = unknown.
current_branch() {
  git -C "$cwd" "$@" symbolic-ref --short -q HEAD 2>/dev/null || true
}

on_protected_branch() {
  local b
  b="$(current_branch "$@")"
  [ -z "$b" ] || [ "$b" = "main" ] || [ "$b" = "master" ]
}

is_protected_ref() {
  case "$1" in
    main | master | refs/heads/main | refs/heads/master) return 0 ;;
  esac
  return 1
}

handle_git() {
  local -a gopts=() pos=()
  local sub="" a
  while [ $# -gt 0 ]; do
    a="$1"
    shift
    case "$a" in
      -C | --git-dir | --work-tree | --namespace | -c | --exec-path)
        case "$a" in
          -C | --git-dir | --work-tree) gopts+=("$a" "${1:-}") ;;
        esac
        shift || true
        ;;
      --git-dir=* | --work-tree=*) gopts+=("$a") ;;
      -*) ;;
      *)
        sub="$a"
        pos=("$@")
        break
        ;;
    esac
  done
  # -C with a relative path is relative to cwd (git -C "$cwd" -C rel works the same).
  case "$sub" in
    push) git_push "${gopts[@]}" -- "${pos[@]}" ;;
    reset)
      for a in "${pos[@]}"; do
        case "$a" in
          --hard | --hard=*)
            if on_protected_branch "${gopts[@]}"; then
              block "git reset --hard on main (or unknown branch) is not allowed"
            fi
            ;;
        esac
      done
      ;;
    tag) git_tag "${pos[@]}" ;;
  esac
}

git_push() {
  local -a gopts=() args=() refs=()
  local a b
  while [ "$1" != "--" ]; do
    gopts+=("$1")
    shift
  done
  shift
  args=("$@")
  local i=0 npos=0 skip=0
  for a in "${args[@]}"; do
    if [ "$skip" -eq 1 ]; then
      skip=0
      continue
    fi
    case "$a" in
      --force | --force-with-lease | --force-with-lease=* | --force-if-includes | --all | --mirror | --tags | --follow-tags | --prune)
        block "git push with $a is not allowed"
        ;;
      -o | --push-option | --repo | --receive-pack | --exec) skip=1 ;;
      --*) ;;
      -*)
        case "$a" in
          *f*) block "git push with $a (force) is not allowed" ;;
        esac
        ;;
      *)
        npos=$((npos + 1))
        if [ "$npos" -gt 1 ]; then refs+=("$a"); fi
        ;;
    esac
    i=$((i + 1))
  done
  for a in "${refs[@]}"; do
    case "$a" in
      +*) block "git push with a + (force) refspec is not allowed" ;;
      *\** | *\?* | *\[*) block "git push with a glob refspec is not allowed" ;;
    esac
    b="${a##*:}"
    case "$b" in
      refs/tags/* | tags/*) block "pushing tags is owner-only" ;;
    esac
    if is_protected_ref "$b" || is_protected_ref "$a"; then
      block "git push to main/master is not allowed"
    fi
    if [ "$b" = "HEAD" ] || [ "$b" = "@" ]; then
      if on_protected_branch "${gopts[@]}"; then
        block "git push of HEAD from main (or unknown branch) is not allowed"
      fi
    fi
  done
  if [ "${#refs[@]}" -eq 0 ]; then
    if on_protected_branch "${gopts[@]}"; then
      block "git push from main (or unknown branch) is not allowed"
    fi
  fi
  check_account
}

git_tag() {
  [ $# -eq 0 ] && return 0
  local a
  case "$1" in
    -l | --list | -n | -n[0-9]* | -v | --verify | --contains | --points-at | --merged | --no-merged | --sort | --sort=* | --format=* | --column | -i | --ignore-case) ;;
    *) block "git tag (create) is owner-only" ;;
  esac
  for a in "$@"; do
    case "$a" in
      --annotate | --sign | --delete | --force | --message | --local-user | --file | --create-reflog)
        block "git tag (create) is owner-only"
        ;;
      --*) ;;
      -[a-zA-Z]*)
        case "$a" in
          -*[asumfdF]*) block "git tag (create) is owner-only" ;;
        esac
        ;;
    esac
  done
}

# gh pr merge: only the main session and the orchestrator, only with --rebase.
check_merge() {
  local a rebase=0
  case "$agent" in
    "" | orchestrator) ;;
    *) block "gh pr merge is blocked for role agents" ;;
  esac
  for a in "$@"; do
    case "$a" in
      --rebase) rebase=1 ;;
      --admin* | --auto* | --squash* | --merge* | -[sm]* | -[!-]*[sm]*)
        block "gh pr merge with $a is not allowed. Use --rebase only"
        ;;
    esac
  done
  [ "$rebase" -eq 1 ] || block "gh pr merge needs --rebase"
}

handle_gh() {
  local -a pos=()
  local a skip=0
  for a in "$@"; do
    if [ "$skip" -eq 1 ]; then
      skip=0
      continue
    fi
    case "$a" in
      -R | --repo | --hostname) skip=1 ;;
      -*) ;;
      *) pos+=("$a") ;;
    esac
  done
  local c0="${pos[0]:-}" c1="${pos[1]:-}"
  case "$c0" in
    release) block "gh release is owner-only" ;;
    alias) block "gh alias could hide a blocked command" ;;
    pr)
      [ "$c1" = "merge" ] && check_merge "$@"
      ;;
    api)
      for a in "$@"; do
        case "$a" in
          */merge | */merge/* | */merge\?* | merge) block "merging through gh api is owner-only" ;;
          *mergePullRequest* | *AutoMerge* | *autoMerge*) block "merging through gh api is owner-only" ;;
          */releases | */releases/* | */git/refs | */git/refs/* | */git/tags | */git/tags/*) block "releases, refs and tags through gh api are owner-only" ;;
        esac
      done
      ;;
    auth) return 0 ;;
  esac
  check_account
}

cli_block() {
  [ -z "$agent" ] || block "a role agent may not start the Claude CLI"
}

# The Claude CLI by name (any path) or by package name.
is_cli() {
  # ml-3qc.1: an http(s) URL is text (for example a PR body line), not a command path.
  case "$1" in
    http://* | https://*) return 1 ;;
  esac
  case "${1##*/}" in
    claude | claude-code) return 0 ;;
  esac
  case "$1" in
    claude@* | claude-code@* | @anthropic-ai/claude-code | @anthropic-ai/claude-code@*) return 0 ;;
  esac
  return 1
}

# Skip the options of a wrapper in TOKS (the caller's array), from index $1.
# $2: short options that take a value. $3: long options that take a value (space list).
# $4: short options whose value is a command line. $5: the same for long options.
# Sets OI to the index of the first token after the options. OCMD=1: OI is a command line.
skip_opts() {
  local i="$1" vs="$2" vl=" $3 " cs="$4" cl=" $5 " t c j rest lname adv
  OCMD=0
  while [ "$i" -lt "${#TOKS[@]}" ]; do
    t="${TOKS[$i]}"
    case "$t" in
      --)
        OI=$((i + 1))
        return
        ;;
      --*=*)
        lname="${t%%=*}"
        lname="${lname#--}"
        if [[ "$cl" == *" $lname "* ]]; then
          TOKS[i]="${t#*=}"
          OI=$i
          OCMD=1
          return
        fi
        i=$((i + 1))
        ;;
      --*)
        lname="${t#--}"
        if [[ "$cl" == *" $lname "* ]]; then
          OI=$((i + 1))
          OCMD=1
          return
        fi
        if [[ "$vl" == *" $lname "* ]]; then i=$((i + 2)); else i=$((i + 1)); fi
        ;;
      -?*)
        adv=1
        for ((j = 1; j < ${#t}; j++)); do
          c="${t:$j:1}"
          rest="${t:$((j + 1))}"
          if [ -n "$cs" ] && [[ "$cs" == *"$c"* ]]; then
            if [ -n "$rest" ]; then
              TOKS[i]="$rest"
              OI=$i
            else
              OI=$((i + 1))
            fi
            OCMD=1
            return
          fi
          if [ -n "$vs" ] && [[ "$vs" == *"$c"* ]]; then
            [ -n "$rest" ] || adv=2
            break
          fi
        done
        i=$((i + adv))
        ;;
      *)
        OI=$i
        return
        ;;
    esac
  done
  OI=$i
}

# mix do: tasks are split by "," or "+" (ml-1a7.12.1.5). Check each "cmd" task as a command.
mix_do() {
  local depth="$1" t w start=1 incmd=0
  shift
  local -a cmdtoks=() parts=()
  # "a,cmd" is two tasks: split each word on commas first.
  for t in "$@"; do
    while [[ "$t" == *,* ]]; do
      [ -n "${t%%,*}" ] && parts+=("${t%%,*}")
      parts+=(",")
      t="${t#*,}"
    done
    [ -n "$t" ] && parts+=("$t")
  done
  for t in "${parts[@]}" ","; do
    w="${t%,}"
    if [ "$incmd" -eq 1 ]; then
      if [ "$t" = "+" ] || [ "$t" = "," ]; then
        incmd=0
      else
        [ -n "$w" ] && cmdtoks+=("$w")
        [ "$w" = "$t" ] || incmd=0
      fi
      if [ "$incmd" -eq 0 ]; then
        mix_cmd_task "$depth" "${cmdtoks[@]}"
        cmdtoks=()
        start=1
      fi
      continue
    fi
    if [ "$t" = "+" ] || [ "$t" = "," ]; then
      start=1
      continue
    fi
    if [ "$start" -eq 1 ] && [ "$w" = "cmd" ] && [ "$w" = "$t" ]; then
      incmd=1
    fi
    start=0
    [ "$w" = "$t" ] || start=1
  done
}

mix_cmd_task() {
  local depth="$1"
  shift
  [ $# -gt 0 ] || return 0
  local -a TOKS=("$@")
  local OI=0 OCMD=0
  skip_opts 0 "" "app cd" "" ""
  [ "$OI" -lt "${#TOKS[@]}" ] || return 0
  check_tokens $((depth + 1)) "${TOKS[@]:$OI}"
}

# Find the command word in a token list and check the command (ml-1a7.12.1.1).
# Shell keywords, assignments and wrappers (with their options) come before it.
check_tokens() {
  local depth="$1"
  shift
  [ "$depth" -le 5 ] || block "command nesting is too deep to check"
  local -a TOKS=("$@")
  local n=$# i=0 j t name OI=0 OCMD=0
  while [ "$i" -lt "$n" ]; do
    t="${TOKS[$i]}"
    case "$t" in
      [A-Za-z_]*=* | '!' | if | then | else | elif | while | until | do | coproc | -*)
        i=$((i + 1))
        continue
        ;;
    esac
    name="${t##*/}"
    case "$name" in
      sudo) skip_opts $((i + 1)) ughpUCDrtT "user group host prompt other-user close-from chdir role type command-timeout" "" "" ;;
      doas) skip_opts $((i + 1)) uC "" "" "" ;;
      env) skip_opts $((i + 1)) uCa "unset chdir argv0" S "split-string" ;;
      exec) skip_opts $((i + 1)) a "" "" "" ;;
      nice) skip_opts $((i + 1)) n "adjustment" "" "" ;;
      ionice) skip_opts $((i + 1)) cnpPu "class classdata pid pgid uid" "" "" ;;
      time) skip_opts $((i + 1)) fo "format output" "" "" ;;
      stdbuf) skip_opts $((i + 1)) ioe "input output error" "" "" ;;
      xargs) skip_opts $((i + 1)) adEILnPs "arg-file delimiter max-lines max-args max-procs max-chars process-slot-var" "" "" ;;
      watch) skip_opts $((i + 1)) nq "interval equexit" "" "" ;;
      nohup | builtin | setsid) skip_opts $((i + 1)) "" "" "" "" ;;
      command)
        # command -v / -V only looks up a name; it runs nothing.
        for ((j = i + 1; j < n; j++)); do
          case "${TOKS[$j]}" in
            --) break ;;
            --*) ;;
            -*[vV]*) return 0 ;;
            -*) ;;
            *) break ;;
          esac
        done
        skip_opts $((i + 1)) "" "" "" ""
        ;;
      timeout)
        skip_opts $((i + 1)) sk "signal kill-after" "" ""
        OI=$((OI + 1)) # the duration
        ;;
      flock)
        # flock [options] file command... or flock [options] file -c command-line
        skip_opts $((i + 1)) wE "timeout conflict-exit-code" c "command"
        if [ "$OCMD" -eq 0 ]; then
          OI=$((OI + 1)) # the lock file
          case "${TOKS[$OI]:-}" in
            -c | --command) OI=$((OI + 1)) ;;
          esac
        fi
        ;;
      find)
        for ((j = i + 1; j < n; j++)); do
          case "${TOKS[$j]}" in
            -exec | -execdir | -ok | -okdir) check_tokens $((depth + 1)) "${TOKS[@]:$((j + 1))}" ;;
          esac
        done
        return 0
        ;;
      mix)
        case "${TOKS[$((i + 1))]:-}" in
          cmd) skip_opts $((i + 2)) "" "app cd" "" "" ;;
          do)
            mix_do "$depth" "${TOKS[@]:$((i + 2))}"
            return 0
            ;;
          *) return 0 ;;
        esac
        ;;
      # Launchers with many options: each word after the launcher can be the command.
      strace | ltrace | systemd-run | screen | tmux | script | su | runuser | chroot | unshare | nsenter | \
        firejail | bwrap | fakeroot | taskset | chrt | numactl | prlimit | unbuffer | xvfb-run | \
        dbus-run-session | sg | parallel | entr)
        for ((j = i + 1; j < n; j++)); do
          case "${TOKS[$j]}" in
            -*) ;;
            *) check_tokens $((depth + 1)) "${TOKS[@]:$j}" ;;
          esac
        done
        return 0
        ;;
      *)
        check_command "$depth" "${TOKS[@]:$i}"
        return 0
        ;;
    esac
    [ "$OI" -gt "$i" ] || return 0
    i=$OI
  done
}

check_command() {
  local depth="$1" name="${2##*/}" t i
  # ml-3qc.1: an http(s) URL in the command-word position is text, not a command.
  case "$2" in
    http://* | https://*) name="" ;;
  esac
  shift 2
  local -a args=("$@")
  case "$name" in
    git) handle_git "${args[@]}" ;;
    gh) handle_gh "${args[@]}" ;;
    # A role agent must not start a new Claude session: it would have no agent_type,
    # so no role limits, or it could start the emergency role (ml-1a7.12.1).
    claude | claude-code) cli_block ;;
    # Package runners (ml-1a7.12.1.2): any argument that names the CLI package.
    npx | bunx | pnpx | npm | yarn | pnpm | bun)
      for t in "${args[@]}"; do
        is_cli "$t" && cli_block
      done
      ;;
    docker | podman | buildah | nerdctl)
      for t in "${args[@]}"; do
        case "$t" in
          push | --push | --push=* | type=registry*) block "image push is owner-only" ;;
        esac
      done
      ;;
    bash | sh | zsh | dash | ksh)
      for ((i = 0; i < ${#args[@]}; i++)); do
        case "${args[$i]}" in
          --*) ;;
          -*c*)
            check_string "${args[*]:$((i + 1))}" $((depth + 1))
            break
            ;;
        esac
      done
      ;;
    eval) check_string "${args[*]}" $((depth + 1)) ;;
  esac
}

check_segment() {
  local seg="$1" depth="$2" t pre rest op drop=0
  local -a raw=() toks=()
  read -ra raw <<<"$seg"
  for t in "${raw[@]}"; do
    t="${t//[\'\"\\]/}"
    [ -n "$t" ] || continue
    if [ "$drop" -eq 1 ]; then
      drop=0
      continue
    fi
    case "$t" in
      *[\<\>]*)
        # A redirection: drop it and its target. A word joined before it stays.
        pre="${t%%[<>]*}"
        rest="${t#"$pre"}"
        op="${rest%%[!<>]*}"
        case "$pre" in
          *[!0-9]*) toks+=("$pre") ;;
        esac
        [ "${#rest}" -gt "${#op}" ] || drop=1
        ;;
      *) toks+=("$t") ;;
    esac
  done
  [ "${#toks[@]}" -gt 0 ] || return 0
  check_tokens "$depth" "${toks[@]}"
}

# join_lines STRING: set two views of STRING (ml-1a7.12.1.8, .10, .11, .12).
# JOINED: each backslash-newline removed where bash removes it. A scanner tracks the
#   states n normal, s '...', a $'...', d "...", c comment, and skips here-document
#   bodies. A $( or ` pushes the state, and the matching ) or ` pops it.
# JOINED_PLAIN: each backslash-newline removed after an odd run of backslashes, in
#   any state. The caller checks both views and blocks if either view blocks, so a
#   scanner state error cannot hide a continuation that bash joins.
# The scanner reads the string in chunks of 256 bytes, because ${s:i:1} on the whole
# string costs time in proportion to its length.
join_lines() {
  JOINED="$1"
  JOINED_PLAIN="$1"
  [[ "$1" == *$'\\\n'* ]] || return 0
  local LC_ALL=C
  local s="$1" out="" c nx n3 st=n stack="" prev=$'\n' ch w dl line rest t
  local -i i=0 n=${#1} base=0 last=0 p dash k
  local -a hd=() hdt=() lines=()
  local -i C=256
  ch="${s:0:C+2}"
  while (( i < n )); do
    if (( i - base >= C )); then
      base=i
      ch="${s:base:C+2}"
    fi
    c="${ch:i-base:1}"
    nx="${ch:i-base+1:1}"
    case "$st" in
      n | d)
        if [[ "$c" == '\' ]]; then
          if [[ "$nx" == $'\n' ]]; then
            out+="${s:last:i-last}"
            last=i+2
          else
            prev="$nx"
          fi
          i+=2
          continue
        fi
        if [[ "$c" == '$' && "$nx" == '(' ]]; then
          stack+="$st"
          st=n
          prev='('
          i+=2
          continue
        fi
        if [[ "$c" == '`' ]]; then
          # A backtick closes the open backtick substitution, or opens a new one.
          if [[ "${stack: -1}" == [ND] ]]; then
            if [[ "${stack: -1}" == N ]]; then st=n; else st=d; fi
            stack="${stack%?}"
          else
            if [[ "$st" == d ]]; then stack+=D; else stack+=N; fi
            st=n
          fi
          prev="$c"
          i+=1
          continue
        fi
        if [[ "$st" == d ]]; then
          [[ "$c" == '"' ]] && st=n
        else
          case "$c" in
            "'")
              if [[ "$prev" == '$' ]]; then st=a; else st=s; fi
              ;;
            '"') st=d ;;
            '(') stack+=P ;;
            ')')
              if [[ -n "$stack" ]]; then
                case "${stack: -1}" in
                  P) stack="${stack%?}" ;;
                  n | d)
                    st="${stack: -1}"
                    stack="${stack%?}"
                    ;;
                esac
              fi
              ;;
            '#')
              if [[ "$prev" == [[:space:]\;\&\|\(\)\<\>] ]]; then st=c; fi
              ;;
            '<')
              # A here-document: << or <<-, not <<<. Keep its delimiter word.
              n3="${ch:i-base+2:1}"
              if [[ "$nx" == '<' && "$n3" != '<' ]]; then
                p=i+2
                dash=0
                if [[ "$n3" == '-' ]]; then
                  dash=1
                  p+=1
                fi
                w="${s:p:256}"
                w="${w#"${w%%[![:blank:]]*}"}"
                w="${w%%[[:space:];|&<>()]*}"
                dl="${w//[\'\"\\]/}"
                if [[ -n "$dl" ]]; then
                  hd+=("$dl")
                  hdt+=("$dash")
                fi
                prev='<'
                i+=2
                continue
              fi
              ;;
            $'\n')
              if (( ${#hd[@]} > 0 )); then
                # Skip each here-document body to the line after its delimiter.
                i+=1
                rest="${s:i}"
                for k in "${!hd[@]}"; do
                  while (( i < n )); do
                    line="${rest%%$'\n'*}"
                    t="$line"
                    if (( hdt[k] )); then t="${line#"${line%%[!$'\t']*}"}"; fi
                    if [[ "$line" == "$rest" ]]; then
                      i=n
                      break
                    fi
                    i+=${#line}+1
                    rest="${rest:${#line}+1}"
                    [[ "$t" == "${hd[k]}" ]] && break
                  done
                done
                hd=()
                hdt=()
                prev=$'\n'
                continue
              fi
              ;;
          esac
        fi
        ;;
      s) [[ "$c" == "'" ]] && st=n ;;
      a)
        if [[ "$c" == '\' ]]; then
          prev="$nx"
          i+=2
          continue
        fi
        [[ "$c" == "'" ]] && st=n
        ;;
      c) [[ "$c" == $'\n' ]] && st=n ;;
    esac
    prev="$c"
    i+=1
  done
  JOINED="$out${s:last}"
  # Plain view: join after an odd run of backslashes.
  out=""
  readarray -t lines <<< "$s"
  for (( k = 0; k < ${#lines[@]}; k++ )); do
    line="${lines[k]}"
    if (( k == ${#lines[@]} - 1 )); then
      out+="$line"
      break
    fi
    t="${line%"${line##*[!\\]}"}"
    if (( (${#line} - ${#t}) % 2 == 1 )); then
      out+="${line%?}"
    else
      out+="$line"$'\n'
    fi
  done
  JOINED_PLAIN="$out"
}

check_string() {
  local s="$1" depth="$2" seg inner whole ph
  local re_sub='\$\(([^()]*)\)' re_bt='`([^`]*)`'
  [ "$depth" -le 5 ] || block "command nesting is too deep to check"
  # File-descriptor forms: >&2, 2>&1, &>file. The & is not a separator here.
  s="${s//>&/> }"
  s="${s//<&/< }"
  s="${s//&>/ >}"
  # Clobber redirection >| is a redirection, not a pipe (ml-1a7.12.1.5).
  s="${s//>|/> }"
  # Command substitution (ml-1a7.12.1.2): check the inner command, then put one word in
  # its place: "claude" if it names the CLI, else a neutral word. So the finder sees
  # "$(which claude) -p" as the CLI in the command-word position only.
  while [[ "$s" =~ $re_sub ]] || [[ "$s" =~ $re_bt ]]; do
    whole="${BASH_REMATCH[0]}"
    inner="${BASH_REMATCH[1]}"
    check_string "$inner" $((depth + 1))
    ph="subst"
    for seg in ${inner//[\'\"\\]/ }; do
      is_cli "$seg" && ph="claude"
    done
    s="${s/"$whole"/$ph}"
  done
  s="${s//\$\(/;}"
  s="${s//\`/;}"
  while IFS= read -r seg || [ -n "$seg" ]; do
    check_segment "$seg" "$depth"
  done < <(printf '%s' "$s" | tr '\n;&|(){}' '\n')
}

# Fail closed: an unexpected error (exit 1, unbound variable) blocks too, because
# Claude Code blocks a tool call only on exit 2.
# A backslash-newline joins two lines into one command (ml-1a7.12.1.4). Join only at
# the top level, then check both views of join_lines (ml-1a7.12.1.8, .10, .11).
# A command over 200000 bytes is not checked: block it, so that a hook timeout
# cannot let it run (ml-1a7.12.1.12).
check_command_text() {
  (( ${#cmd} <= 200000 )) || block "command is too long to check (over 200000 bytes)"
  join_lines "$cmd"
  check_string "$JOINED" 0
  [[ "$JOINED_PLAIN" == "$JOINED" ]] || check_string "$JOINED_PLAIN" 0
}
(check_command_text) || exit 2
exit 0
