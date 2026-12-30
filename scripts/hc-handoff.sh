#!/usr/bin/env bash
# hc-handoff.sh — handoff → /clear → reload (→ resume) for Claude Code, Codex or Muse Code in a herdr-core (hc) terminal.
#
#   hc-handoff.sh path                       print a fresh handoff file path (creates the dir)
#   hc-handoff.sh start <load|auto> <file>   arm the reload and detach the driver; prints "launched"
#                                            (<file> = "-": read the note from stdin, print its path)
#   hc-handoff.sh run <terminal> <mode> <file>  the driver itself (normally started by `start`)
#   hc-handoff.sh resume <terminal> [answer]  run a stopped loop's note again (waiting_on is
#                                            taken as answered; the answer goes into the prompt)
#   hc-handoff.sh session-start              SessionStart hook: after /clear, load the armed note
#   hc-handoff.sh stop                       Stop hook: tell the driver the main reply has ended
#   hc-handoff.sh compacted                  SessionStart hook (compact): flag a looping slot
#   hc-handoff.sh stop-failure               StopFailure hook: record and report an API error
#
# Modes:
#   load  /clear, then the SessionStart hook puts the note into the new context. Nothing else.
#   auto  same, then the driver sends a prompt: pick the best goal from the note and execute it.
#
# The driver waits for the current reply to end (Stop hook; background agents may keep running,
# they survive /clear), checks the note, and sends /clear. It never
# sends /clear if the terminal is blocked, errored, the note is missing or the input box
# will not empty (leftover text would swallow it). After /clear it
# waits for the hook's "loaded" signal (not for a turn to end) before sending anything.
# A failure labels the terminal handoff=failed:<reason> and runs HERDR_HANDOFF_NOTIFY.
#
# Loop: a note whose front matter has `round:` is a round of handoff-loop. Before /clear the
# driver stops the loop (no /clear) on $DIR/STOP or $DIR/STOP.<terminal>, round > max, a
# non-empty waiting_on, no progress for 2 rounds, or a passing `verify:` command; a failing
# verify's output goes into the next prompt. Progress is a new HEAD, or a new output of the
# optional `progress:` command. An optional `wait_until:` command is run first, every
# WAIT_INTERVAL seconds until it succeeds; a round that waited is not counted as no progress.
#
# Environment:
#   HERDR_HANDOFF_DIR          where notes go (default: ~/handoffs)
#   HERDR_HANDOFF_AUTO_PROMPT  prompt sent in auto mode; "{file}" is replaced with the path
#   HERDR_HANDOFF_MAX_WAIT     seconds to wait for the reply to end before giving up (14400)
#   HERDR_HANDOFF_SETTLE       seconds to wait after the note is loaded before the auto prompt (0.5)
#   HERDR_HANDOFF_HC_TIMEOUT   seconds allowed for each hc call made from a hook or `start` (6)
#   HERDR_HANDOFF_NOTIFY       shell command run on a failure or a stopped loop; "$1" = the message
#   HERDR_HANDOFF_VERIFY_TIMEOUT  seconds allowed for each verify, progress or wait_until run (1800)
#   HERDR_HANDOFF_WAIT_INTERVAL   seconds between wait_until runs (60)
#   HERDR_HANDOFF_TYPING_IDLE  seconds the input box must stay unchanged after someone typed (10)
#   HERDR_HANDOFF_WAIT_MAX        seconds to wait for wait_until before stopping the loop (21600)
#
# Portability: must run with macOS's /bin/bash 3.2 and BSD userland. flock, setsid, timeout,
# realpath and /proc are used when present and replaced when not.
set -uo pipefail

# A running agent keeps calling the plugin copy it started with. When a newer copy of this
# plugin is installed beside it (Claude Code's and Codex's caches keep one directory per
# version), run that one instead, so an update applies to running sessions without a restart.
# Muse Code's cache is not version-named and its hooks need approval after an update, so it is
# left alone. New hook registrations (hooks/hooks.json) still need a new session, and every
# later version must keep accepting the subcommands older hooks and skills call.
ver_gt() {
  local IFS=. a b i
  read -r -a a <<<"$1"; read -r -a b <<<"$2"
  for i in 0 1 2; do
    (( 10#${a[i]} > 10#${b[i]} )) && return 0
    (( 10#${a[i]} < 10#${b[i]} )) && return 1
  done
  return 1
}
newest_copy() {
  local self=$1 d v best="" bestv=""
  [[ ${self##*/} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
  for d in "${self%/*}"/*; do
    v=${d##*/}
    [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -f $d/scripts/hc-handoff.sh ]] || continue
    if [[ -z $bestv ]] || ver_gt "$v" "$bestv"; then best=$d bestv=$v; fi
  done
  printf '%s' "$best"
}
if [[ -z ${HERDR_HANDOFF_FORWARDED:-} ]]; then
  _self=$(cd "${0%/*}/.." 2>/dev/null && pwd -P)
  _newest=$(newest_copy "$_self")
  if [[ -n $_newest && $_newest != "$_self" ]]; then
    HERDR_HANDOFF_FORWARDED=1 exec "$_newest/scripts/hc-handoff.sh" "$@"
  fi
fi

DIR="${HERDR_HANDOFF_DIR:-$HOME/handoffs}"
STATE="$DIR/.state"
LOG="$DIR/.hc-handoff.log"
PROC="${HERDR_HANDOFF_PROC:-/proc}"   # overridden only by tests
DEFAULT_AUTO_PROMPT='引継書 {file} がコンテキストに読み込まれていなければ、まず {file} を読んでください。そのうえで、実際のファイル・git・プロセスの状態を確認して引継書と食い違いがないか確かめ、引継書・ユーザーの制約・メモリを踏まえて最適と思われるゴールを自分で設定し、ゴールと完了条件を 3 行以内で宣言してから、確認待ちをせずに自律的に実行してください。不可逆な操作や外部への公開（push・マージ・投稿・削除など）は、引継書かメモリで許可されているもの以外は実行前に確認してください。'
DEFAULT_LOOP_PROMPT='handoff-loop のラウンド {round}/{max} です。引継書 {file} がコンテキストに読み込まれていなければ、まず {file} を読んでください。実際のファイル・git・プロセスの状態を確認して引継書と食い違いがないか確かめ、引継書の goal と題材の優先順位から、このラウンドでやる題材を 3 行以内で宣言し、確認待ちをせずに実行してください。各題材の区切り（コミット・テスト・レビュー対応が済んだ時点）ごとに、次のどれかに当てはまれば herdr-handoff:handoff-loop スキルを呼んでください: (1) {compacted} がある (2) このラウンドで題材を 2 件終えた (3) 次の題材の種類が今までと大きく違う。当てはまらなければ次の題材に進んでください。不可逆な操作や外部への公開（push・マージ・投稿・削除など）は、引継書かメモリで許可されているもの以外は実行前に確認してください。'
LOOP_KEYS="round max goal done_when verify waiting_on"

die() { echo "hc-handoff: $*" >&2; exit 1; }
log() { mkdir -p "$DIR"; printf '%s [%s] %s\n' "$(date '+%F %T')" "${LOGTAG:-?}" "$*" >>"$LOG"; }

have() { command -v "$1" >/dev/null 2>&1; }

# bounded <seconds> <command...>: like timeout(1), which macOS does not have.
bounded() {
  if have timeout; then timeout "$@"; return; fi
  if have gtimeout; then gtimeout "$@"; return; fi
  local s=$1 cmd dog rc; shift
  "$@" &
  cmd=$!
  # The watchdog must not hold our stdout: a caller's $(...) would wait for it.
  ( z=""; trap '[[ -n $z ]] && kill "$z" 2>/dev/null; exit' TERM
    sleep "$s" & z=$!
    wait "$z" && kill "$cmd" ) </dev/null >/dev/null 2>&1 &
  dog=$!
  wait "$cmd"; rc=$?
  kill "$dog" 2>/dev/null; wait "$dog" 2>/dev/null
  (( rc == 143 )) && rc=124
  return "$rc"
}

# hc as an outside controller, bounded so a slow hc cannot stall a hook.
hcq() { bounded "${HERDR_HANDOFF_HC_TIMEOUT:-6}" env -u HC_TERMINAL_ID -u HC_SCOPE hc "$@" 2>/dev/null; }

# report <terminal> <label> <message>: label the terminal handoff=<label> and run the notify
# command, so a failure is seen without anyone reading the log.
report() {
  [[ -n $1 ]] && have hc && hcq label "$1" "handoff=$2" >/dev/null
  [[ -n ${HERDR_HANDOFF_NOTIFY:-} ]] &&
    bounded 30 sh -c "$HERDR_HANDOFF_NOTIFY" hc-handoff "hc-handoff ${1:-?}: $3" </dev/null >/dev/null 2>&1
  return 0
}

# fm <file> <key>: a value from the note's YAML-style front matter (one line, taken as written;
# " #" starts a comment except in the commands verify, progress and wait_until); fails if the
# key is absent.
fm() {
  awk -v k="$2" 'NR == 1 { if ($0 != "---") exit; next }
    $0 == "---" { exit }
    index($0, k ":") == 1 { v = substr($0, length(k) + 2); if (k != "verify" && k != "progress" && k != "wait_until") sub(/[ \t]+#.*$/, "", v)
      sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v); print v; f = 1; exit }
    END { exit !f }' "$1"
}

# The keys a loop note lacks (empty output: complete).
fm_missing() { local k; for k in $LOOP_KEYS; do fm "$1" "$k" >/dev/null || printf '%s ' "$k"; done; }

# One driver per slot: flock where there is one, else a directory holding a file named by
# the owner's pid. mkdir is atomic; a dead owner's lock is reclaimed. Reclaiming removes only
# a dead pid's file and then only an empty directory, so a live owner is never displaced.

# Is pid $1 a live driver for slot $2? (A reused pid must not be mistaken for one.)
driver_alive() {
  [[ $1 =~ ^[0-9]+$ ]] && kill -0 "$1" 2>/dev/null || return 1
  local c; c=$(ps -ww -o command= -p "$1" 2>/dev/null) || return 0
  [[ -z $c || $c == *"hc-handoff.sh run ${2#hc-} "* ]]
}

# Does a driver hold slot $1? Clears a stale mkdir lock on the way.
lock_held() {
  if have flock; then
    [[ -f "$STATE/$1.lock" ]] && ! flock -n "$STATE/$1.lock" true
    return
  fi
  local d="$STATE/$1.lockd" f live=0 empty=1
  [[ -d $d ]] || return 1
  for f in "$d"/*; do
    [[ -e $f ]] || continue
    empty=0
    if driver_alive "${f##*/}" "$1"; then live=1; else rm -f "$f"; fi
  done
  (( live )) && return 0
  # An empty lock is one being taken, unless it has stayed empty for over a minute.
  (( empty )) && [[ -z $(find "$d" -prune -mmin +1 2>/dev/null) ]] && return 0
  rmdir "$d" 2>/dev/null
  [[ -d $d ]]
}

# The pid of the driver holding slot $1.
lock_holder() {
  if have flock; then cat "$STATE/$1.pid" 2>/dev/null; return; fi
  local f
  for f in "$STATE/$1.lockd"/*; do [[ -e $f ]] && { printf '%s' "${f##*/}"; return; }; done
}

lock_release() { rm -f "$STATE/$1.lockd/$$"; rmdir "$STATE/$1.lockd" 2>/dev/null; }

# Take slot $1 for the rest of this process's life.
lock_acquire() {
  if have flock; then
    exec 9>"$STATE/$1.lock"
    flock -n 9
    return
  fi
  local d="$STATE/$1.lockd" f
  if ! mkdir "$d" 2>/dev/null; then
    lock_held "$1" && return 1
    mkdir "$d" 2>/dev/null || return 1
  fi
  { : >"$d/$$"; } 2>/dev/null || return 1
  # Whoever wrote second sees both files and backs off.
  for f in "$d"/*; do
    [[ $f == "$d/$$" ]] || { lock_release "$1"; return 1; }
  done
  trap "lock_release '$1'" EXIT
}

# Run a command cut loose from this terminal and process group, so it outlives the tool call.
detach() {
  if have setsid; then
    setsid -f "$@" >/dev/null 2>&1 </dev/null
  elif have perl; then   # shipped with macOS
    perl -e 'use POSIX "setsid"; defined(my $p = fork) or exit 1; exit 0 if $p;
             setsid() != -1 or exit 1; exec { $ARGV[0] } @ARGV; exit 127' \
      "$@" >/dev/null 2>&1 </dev/null
  else
    set -m   # job control: the child gets its own process group
    nohup "$@" >/dev/null 2>&1 </dev/null &
    disown
    set +m
  fi
}

# Absolute path of the existing file $1.
abspath() {
  if have realpath; then realpath "$1"; return; fi
  local d; d=$(CDPATH= cd "$(dirname "$1")" && pwd -P) || return 1
  printf '%s/%s\n' "$d" "$(basename "$1")"
}

# HC_TERMINAL_ID in process $1's environment, if it can be read.
proc_terminal_id() {
  if [[ -d $PROC/$$ ]]; then
    tr '\0' '\n' 2>/dev/null <"$PROC/$1/environ" | sed -n 's/^HC_TERMINAL_ID=//p' | head -n1
  else
    # macOS: ps prints the environment after the arguments, so the last match is the variable.
    ps eww -o command= -p "$1" 2>/dev/null | tr ' ' '\n' | sed -n 's/^HC_TERMINAL_ID=//p' | tail -n1
  fi
}

# Is there a process $1 that we can see?
proc_visible() {
  if [[ -d $PROC/$$ ]]; then [[ -d $PROC/$1 ]]
  else ps -p "$1" >/dev/null 2>&1
  fi
}

# Is $1 inside (or equal to) directory $2?
under() { [[ $1 == "$2" || $1 == "$2"/* ]]; }

# The hc terminal this process runs in; $1 = the agent's working directory, further
# arguments = when given, only these terminals qualify (the hooks pass the armed ones).
#
# An HC_TERMINAL_ID (from the environment or, since Muse Code strips it from hooks, from the
# nearest ancestors) is trusted when that terminal's process is one of our ancestors, or when
# hc cannot tell. It is rejected when hc says the terminal is gone or not ours: Codex runs
# commands and hooks in a shared app-server daemon whose environment names whichever
# terminal first started it. Then the terminal is looked up by directory instead.
hc_terminal() {
  local dir=$1; shift
  local cands=() pid=$PPID v n=0 c unknown=""
  [[ -n "${HC_TERMINAL_ID:-}" ]] && cands+=("$HC_TERMINAL_ID")
  while [[ $pid =~ ^[0-9]+$ ]] && (( pid > 1 && n++ < 40 )); do
    v=$(proc_terminal_id "$pid")
    if [[ -n $v ]] && ! printf '%s\n' ${cands[@]+"${cands[@]}"} | grep -qxF -- "$v"; then cands+=("$v"); fi
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
  done
  if ! command -v hc >/dev/null || ! command -v jq >/dev/null; then
    (( ${#cands[@]} )) && printf '%s' "${cands[0]}"
    return
  fi
  for c in ${cands[@]+"${cands[@]}"}; do
    owns_terminal "$c"
    case $? in
      0) printf '%s' "$c"; return ;;
      2) [[ -n $unknown ]] || unknown=$c ;;
    esac
  done
  [[ -n $unknown ]] && { printf '%s' "$unknown"; return; }
  [[ -n ${HC_OWN_ONLY:-} ]] || terminal_by_cwd "$dir" "$@"
}

# 0: terminal $1's process (or its foreground process) is an ancestor of this one.
# 1: it is not (or hc says the terminal does not exist). 2: cannot tell (hc failed or timed
# out, or its processes are not visible here, e.g. inside a PID namespace sandbox).
owns_terminal() {
  local j rc p pid n seen=0
  j=$(hcq get "$1" --json); rc=$?
  (( rc == 3 )) && return 1
  (( rc == 0 )) || return 2
  # A finished terminal is no one's, even though its pid can no longer be seen (Codex's
  # long-lived daemon keeps the ID of the terminal that started it, long after it ended).
  [[ $(jq -r '.state // "live"' <<<"$j" 2>/dev/null) == live ]] || return 1
  for p in $(jq -r '.pid, .foreground.pid | select(. != null)' <<<"$j" 2>/dev/null); do
    proc_visible "$p" && seen=1
    pid=$$ n=0
    while [[ $pid =~ ^[0-9]+$ ]] && (( pid > 1 && n++ < 40 )); do
      [[ $pid == "$p" ]] && return 0
      pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    done
  done
  (( seen )) && return 1
  return 2
}

# This agent's live terminal for directory $1 (the terminal was started there or, failing
# that, in the nearest parent directory). With further arguments, the only one of those terminals; otherwise the only one
# in an active turn (every caller runs inside a turn), so an idle session is never picked.
terminal_by_cwd() {
  local dir=$1; shift
  local app a c st d best=-1 hits=()
  app=$(hook_app)
  while IFS=$'\t' read -r a c st; do
    [[ -n $a ]] || continue
    d=$(cd "$c" 2>/dev/null && pwd -P) || continue
    under "$dir" "$d" || continue
    if (( $# )); then
      printf '%s\n' "$@" | grep -qxF -- "$a" || continue
    else
      [[ $st == working || $st == blocked ]] || continue
    fi
    # The terminal started deepest (closest to $dir) wins; a tie is ambiguous.
    if (( ${#d} > best )); then best=${#d}; hits=("$a")
    elif (( ${#d} == best )); then hits+=("$a"); fi
  done < <(hcq ls --json | jq -r --arg app "$app" \
             '.terminals[]? | select(.state == "live" and ($app == "" or .agent == $app)) | [.address, .cwd, .status] | @tsv')
  (( ${#hits[@]} == 1 )) && printf '%s' "${hits[0]}"
}

# Which agent runs this hook (hc's app names), from where the plugin was installed.
hook_app() {
  if [[ -n "${MUSE_PLUGIN_ROOT:-}${MUSE_SESSION_ID:-}" ]]; then printf muse
  elif [[ $0 == */.codex/* ]]; then printf codex
  elif [[ $0 == */.claude/* ]]; then printf claude-code
  fi
}

# One slot per terminal (or per directory outside herdr-core): slot_key <terminal> <dir>.
slot_key() {
  if [[ -n $1 ]]; then printf 'hc-%s' "$1"
  else printf 'dir-%s' "$(printf '%s' "$2" | cksum | cut -d' ' -f1)"; fi
}

# The slot a hook acts on; $1 = the hook's JSON input. Prints nothing when no handoff is
# armed for this directory, which is the common case and costs no hc call.
hook_cwd() {
  local cwd; cwd=$(jq -r '.cwd // empty' 2>/dev/null <<<"$1")
  [[ -n $cwd ]] || cwd=$PWD
  cd "$cwd" 2>/dev/null && pwd -P || printf '%s' "$PWD"
}

hook_slot() {
  local cwd p d ttl key armed=() terms=() far=() t=""
  cwd=$(hook_cwd "$1")
  for p in "$STATE"/*.pending; do
    [[ -f $p ]] || continue
    { read -r _; read -r _; read -r ttl; read -r _; read -r d; } <"$p"
    [[ $ttl =~ ^[0-9]+$ ]] || ttl=120
    # A stale arm (its driver was killed) must not cost every hook an hc call.
    [[ -n $(find "$p" -mmin "+$ttl" 2>/dev/null) ]] && continue
    key=$(basename "$p" .pending)
    # Arms are tagged with the directory `start` ran in; untagged ones (older versions) match.
    if [[ -z $d ]] || under "$cwd" "$d" || under "$d" "$cwd"; then
      armed+=("$key")
      [[ $key == hc-* ]] && terms+=("${key#hc-}")
    elif [[ $key == hc-* ]]; then
      # The agent may have cd'd elsewhere in the command that ran `start`: such an arm is
      # taken only by the terminal this hook provably runs in, never by directory.
      far+=("${key#hc-}")
    fi
  done
  (( ${#armed[@]} + ${#far[@]} )) || return 0
  if (( ${#terms[@]} )); then
    t=$(hc_terminal "$cwd" "${terms[@]}")
  elif (( ${#far[@]} )); then
    t=$(HC_OWN_ONLY=1 hc_terminal "$cwd" "${far[@]}")
  fi
  [[ -n $t && -f "$STATE/hc-$t.pending" ]] && { printf 'hc-%s' "$t"; return; }
  key=$(slot_key "" "$cwd")
  [[ -f "$STATE/$key.pending" ]] && { printf '%s' "$key"; return; }
  log "hook: armed slot(s) ${armed[*]+${armed[*]}} ${far[*]+${far[*]/#/hc-}} ignored: cwd=$cwd, no matching terminal"
  return 0
}

# The looping slot a hook runs in ($1 = the hook's JSON input), or nothing. Calls hc only
# while some terminal is in a loop.
loop_slot() {
  local p t terms=()
  for p in "$STATE"/hc-*.loop; do [[ -f $p ]] && terms+=("$(basename "$p" .loop)"); done
  (( ${#terms[@]} )) || return 0
  t=$(hc_terminal "$(hook_cwd "$1")" "${terms[@]#hc-}")
  [[ -n $t && -f "$STATE/hc-$t.loop" ]] && printf 'hc-%s' "$t"
}

cmd_path() {
  mkdir -p "$DIR" || die "cannot create $DIR"
  local base n=1 f
  base="$DIR/$(date +%Y%m%d-%H%M%S)-$(basename "$PWD")"
  f="$base.md"
  while [[ -e $f ]]; do f="$base-$((++n)).md"; done
  printf '%s\n' "$f"
}

cmd_start() {
  local mode="${1:?usage: start <load|auto> <file>}" f="${2:?usage: start <load|auto> <file>}"
  [[ $mode == load || $mode == auto ]] || die "mode must be load or auto"
  if [[ $f == - ]]; then
    # Note on stdin: save it to a fresh path (one command for sandboxed agents). Drop a
    # heredoc terminator that was indented and so did not end the heredoc.
    f=$(cmd_path) || exit 1
    sed '/^[[:space:]]*HANDOFF_EOF[[:space:]]*$/d' >"$f" || die "cannot write $f"
    echo "$f"
  fi
  [[ -s "$f" ]] || die "handoff file is missing or empty: $f"
  grep -q '^[[:space:]]*# ' "$f" || die "handoff file has no '# ' heading: $f"
  if fm "$f" round >/dev/null; then
    local miss; miss=$(fm_missing "$f")
    [[ -z $miss ]] || die "loop note's front matter lacks: $miss($f)"
    [[ $(fm "$f" round) =~ ^[0-9]+$ && $(fm "$f" max) =~ ^[0-9]+$ ]] || die "round and max must be numbers: $f"
  fi
  f=$(abspath "$f")
  mkdir -p "$STATE" || die "cannot create $STATE"
  local dir t key; dir=$(pwd -P); t=$(hc_terminal "$dir"); key=$(slot_key "$t" "$dir")

  # A driver still waiting from an earlier handoff in this terminal would act on its own
  # (older) note: stop it before arming the new one.
  if lock_held "$key"; then
    local old; old=$(lock_holder "$key")
    [[ $old =~ ^[0-9]+$ ]] && kill "$old" 2>/dev/null
    local i; for i in $(seq 1 30); do lock_held "$key" || break; sleep 0.1; done
    ! lock_held "$key" || die "an earlier handoff driver is still running (pid ${old:-?})"
  fi

  # Arm the SessionStart hook. Works even without hc (manual /clear).
  printf '%s\n%s\n%s\n%s\n%s\n' "$mode" "$f" 120 "" "$dir" >"$STATE/$key.pending"
  rm -f "$STATE/$key.loaded" "$STATE/$key.stopped" "$STATE/$key.halted" "$STATE/$key.answer"

  if [[ -z $t ]] || ! command -v hc >/dev/null || ! command -v jq >/dev/null; then
    log "start: armed without a driver (no hc terminal found): $f"
    report "$t" armed-no-hc "no driver; /clear by hand to load $f"
    echo "armed (no hc): run /clear yourself; the note will be loaded"
    return 0
  fi
  detach "$0" run "$t" "$mode" "$f" || die "failed to detach"
  echo launched
}

cmd_run() {
  local T="${1:?terminal}" mode="${2:?mode}" F="${3:?file}"
  LOGTAG=$T
  local key="hc-$T"
  # Talk to hc as an outside controller, not as a child of the terminal we drive.
  unset HC_TERMINAL_ID HC_SCOPE
  mkdir -p "$STATE"

  lock_acquire "$key" || { log "already running; abort"; exit 1; }
  echo $$ >"$STATE/$key.pid"

  status() { hc get "$T" --json 2>/dev/null | jq -r '.status.state // "none"'; }
  turn() { hc get "$T" --json 2>/dev/null | jq -r '.turn // 0'; }
  # The input box as hc reads it: a line starting with the prompt mark (❯ Claude Code and
  # Muse Code, › Codex) down to the rule or blank line under it. Past messages in the
  # transcript start with the same mark, so only the box itself counts: under a rule (Claude
  # Code, Muse Code) or, for Codex, ending at most 3 lines above the bottom of the screen.
  # Empty when there is no such box (a dialog or menu hides it).
  input_box() {
    # Bytes, not characters (C locale), so Codex's animated braille dots (U+2800-U+28FF)
    # drawn over an empty box can be dropped: they would never let the box look settled.
    hc read "$T" 2>/dev/null | LC_ALL=C awk '
      { gsub(/\342[\240-\243][\200-\277]/, ""); line[NR] = $0 }
      END {
        last = NR; while (last > 0 && line[last] ~ /^[ \t]*$/) last--
        for (i = 1; i <= last; i++) {
          if (line[i] !~ /^(❯|›)/) continue
          buf = ""; e = i
          for (k = i; k <= last; k++) {
            if (line[k] ~ /^[ \t]*$/ || index(line[k], "────────") == 1) break
            buf = buf line[k] "\n"; e = k
          }
          if ((i > 1 && index(line[i-1], "────────") == 1) || (line[i] ~ /^›/ && last - e <= 3)) found = buf
        }
        printf "%s", found
      }'
  }
  # clear_input [noesc]: empty the input box.
  # Keys checked in Claude Code, Codex and Muse Code: ctrl+u, ctrl+k, backspace and delete
  # remove a line and join the next, whatever the cursor's place, and do nothing in an empty
  # box; one esc closes a slash-command menu and does nothing in an empty box. Not ctrl+c
  # (quits Codex when empty) and never two esc (Claude Code's rewind menu). A grey suggestion
  # or placeholder cannot be told from text, so "empty" is: another round changes nothing.
  local CLEAR_KEYS=()
  for n in 1 2 3 4 5 6 7 8; do CLEAR_KEYS+=(ctrl+u ctrl+k backspace delete); done
  clear_input() {
    local prev cur n
    # esc would interrupt a turn or answer a dialog: only when the agent is idle or done.
    if [[ ${1:-} != noesc ]]; then
      case "$(status)" in idle|done) hcq keys "$T" esc >/dev/null; sleep 0.3 ;; esac
    fi
    prev=$(input_box)
    # Whatever is about to be wiped may be someone's draft: keep a copy.
    local p=${prev#❯}; p=${p#›}
    [[ $p =~ [^[:space:]] ]] && { printf '%s [%s]\n%s\n' "$(date '+%F %T')" "$T" "$prev" >>"$DIR/.cleared-input"
                                 log "input box text saved to $DIR/.cleared-input before emptying it"; }
    for n in 1 2 3 4 5 6; do
      [[ -n $prev ]] || return 1
      hcq keys "$T" "${CLEAR_KEYS[@]}" >/dev/null || return 1
      sleep 0.3
      cur=$(input_box)
      [[ $cur == "$prev" ]] && return 0
      prev=$cur
    done
    return 1
  }
  # Someone typing changes the box between reads: wait until it has stayed unchanged for
  # TYPING_IDLE seconds, so clear_input neither fails nor cuts them off mid-word. 1: a turn
  # started meanwhile (they sent it).
  quiet_input() {
    local tn prev cur typing=0 tc
    tn=$(turn); prev=$(input_box)
    while :; do
      sleep "${HERDR_HANDOFF_TYPING_POLL:-1}"
      [[ $(turn) == "$tn" ]] || { log "a turn started while checking the input box"; return 1; }
      cur=$(input_box)
      if [[ $cur != "$prev" ]]; then
        (( typing )) || log "someone is typing; waiting until the input box stays unchanged"
        typing=1 tc=$(date +%s)
      elif (( ! typing || $(date +%s) - tc >= ${HERDR_HANDOFF_TYPING_IDLE:-10} )); then
        return 0
      fi
      prev=$cur
      (( $(date +%s) < deadline )) || fail timeout "input box kept changing; abort (no /clear)"
    done
  }
  # Only touch the slot while it still holds our note (a newer handoff replaces it).
  ours() { [[ $(sed -n 2p "$STATE/$key.pending" 2>/dev/null) == "$F" ]]; }
  disarm() { ours && rm -f "$STATE/$key.pending"; }
  # fail <reason> <log message>: give up on this handoff and say so.
  fail() { log "$2"; disarm; rm -f "$STATE/$key.loop"; report "$T" "failed:$1" "$2 ($F)"; exit 1; }
  # halt <label> <message>: end the loop here, without /clear; `resume` can run the note again.
  halt() {
    log "loop stopped: $2"; disarm; rm -f "$STATE/$key.loop"
    printf '%s\n%s\n' "$F" "$D" >"$STATE/$key.halted"
    report "$T" "$1" "loop stopped: $2 ($F) goal: $(fm "$F" goal); waiting_on: $(fm "$F" waiting_on); last: $(grep -m1 '^# ' "$F" | sed 's/^# //')"
    exit 0
  }
  stop_file() { [[ -e $DIR/STOP || -e $DIR/STOP.$T ]] && halt stopped:stop-file "STOP file ($DIR/STOP or $DIR/STOP.$T)"; return 0; }
  # A loop command, run in the start directory; its output goes to $vout.
  loopcmd() { (cd "${D:-.}" && bounded "${HERDR_HANDOFF_VERIFY_TIMEOUT:-1800}" bash -c "$1") </dev/null >"$vout" 2>&1; }
  # After a long command: check again that nothing else started meanwhile.
  recheck() {
    ours || { log "superseded by a newer handoff; stop"; exit 0; }
    s=$(status)
    case "$s" in working|idle|done) ;; *) fail "status-$s" "status=$s after $1; abort (no /clear)" ;; esac
  }
  # arm <expiry-minutes>: (re-)write the slot the SessionStart hook consumes.
  local D; D=$(sed -n 5p "$STATE/$key.pending" 2>/dev/null)
  arm() { printf '%s\n%s\n%s\n%s\n%s\n' "$mode" "$F" "$1" "$app" "$D" >"$STATE/$key.pending"; }

  # Claude Code runs the SessionStart hook on /clear itself. Codex and Muse Code run it
  # lazily, when the first prompt of the new session is submitted. Unknown: assume lazy,
  # which also works (more slowly) for Claude Code.
  local app="" lazy=1 n
  for n in 1 2 3; do
    app=$(hc get "$T" --json 2>/dev/null | jq -r '.status.app // .agent // ""')
    [[ -n $app ]] && break; sleep 0.5
  done
  [[ $app == claude-code ]] && lazy=0

  log "start mode=$mode app=${app:-?} file=$F"
  hcq label "$T" handoff= >/dev/null   # clear an earlier failure

  # 1. Wait until the /handoff reply ends. The Stop hook touches <key>.stopped when the main
  #    reply ends, even while background agents/shells keep the terminal "working"; those
  #    survive /clear, so they need not finish first. Fallback (hook did not run): idle/done
  #    stable for 2s. error/missing aborts; blocked aborts too, except right after start
  #    (hc may still report the approval prompt that let this script run).
  local t0; t0=$(date +%s)
  local deadline=$(( t0 + ${HERDR_HANDOFF_MAX_WAIT:-14400} )) s i=0
  fresh() { (( $(date +%s) - t0 < 15 )); }
  wait_reply() {
  while :; do
    (( $(date +%s) < deadline )) || fail timeout "timeout waiting for turn end; abort"
    if [[ -e "$STATE/$key.stopped" ]]; then
      rm -f "$STATE/$key.stopped"
      s=$(status)
      while [[ $s == blocked ]] && fresh; do sleep 0.5; s=$(status); done
      # Lazy agents refuse /clear while the turn is still winding down: wait for idle/done.
      while (( lazy )) && [[ $s == working ]] && (( $(date +%s) < deadline )); do
        sleep 0.2; s=$(status)
      done
      case "$s" in
        working|idle|done) log "reply ended (Stop hook, status=$s)"; sleep 0.5; return ;;
        *) fail "status-$s" "status=$s; abort (no /clear)" ;;
      esac
    fi
    if (( i++ % 10 == 0 )); then   # hc every ~2s; the Stop signal every 0.2s
      s=$(status)
      case "$s" in
        working) ;;
        blocked) fresh || fail blocked "status=$s; abort (no /clear)" ;;
        idle|done) sleep 2; [[ $(status) == "$s" ]] && { log "reply ended (status=$s)"; return; } ;;
        *) fail "status-$s" "status=$s; abort (no /clear)" ;;
      esac
    fi
    sleep 0.2
  done
  }
  wait_reply

  ours || { log "superseded by a newer handoff; stop"; exit 0; }
  if [[ ! -s "$F" ]] || ! grep -q '^[[:space:]]*# ' "$F"; then
    fail note "note missing/empty/no heading; abort (no /clear)"
  fi

  # Loop: decide here, outside the agent, whether another round runs.
  local round="" max vcmd wcmd pcmd vrc vout="$STATE/$key.verify" vnote="" head waited=0 pfail=0 answer
  if round=$(fm "$F" round); then
    round=$((10#$round)) max=$((10#$(fm "$F" max)))   # base 10: "08" is not octal
    stop_file
    # Resumed by `resume`: waiting_on is answered.
    if [[ -f "$STATE/$key.answer" ]]; then
      answer=$(cat "$STATE/$key.answer"); rm -f "$STATE/$key.answer"
      vnote=$(printf '\n\nこのループは waiting_on（%s）で止まっていて、オーナーの指示で再開しました。オーナーの回答: %s\n次の引継書の waiting_on は、回答で片付いていれば none にしてください。' \
              "$(fm "$F" waiting_on)" "${answer:-（なし）}")
    else
      case "$(fm "$F" waiting_on)" in ""|none|null|"~"|-|なし) ;; *) halt stopped:waiting "waiting_on: $(fm "$F" waiting_on)" ;; esac
    fi
    # External work (CI, another tool's PR): wait for it rather than stop.
    wcmd=$(fm "$F" wait_until) || wcmd=""
    if [[ -n $wcmd && $wcmd != none ]]; then
      local wend=$(( $(date +%s) + ${HERDR_HANDOFF_WAIT_MAX:-21600} ))
      until loopcmd "$wcmd"; do
        (( waited )) || { log "wait_until: waiting for: $wcmd"; hcq label "$T" handoff=waiting >/dev/null; }
        waited=1
        (( $(date +%s) < wend )) || halt stopped:wait-timeout "wait_until not met in ${HERDR_HANDOFF_WAIT_MAX:-21600}s: $wcmd"
        sleep "${HERDR_HANDOFF_WAIT_INTERVAL:-60}"
        stop_file
        ours || { log "superseded by a newer handoff; stop"; exit 0; }
      done
      (( waited )) && { log "wait_until: met"; hcq label "$T" handoff= >/dev/null; recheck wait_until; }
    fi
    vcmd=$(fm "$F" verify)
    if [[ -n $vcmd && $vcmd != none ]]; then
      log "verify: $vcmd"
      # To a file, not $(...): processes verify leaves behind must not hold the driver.
      loopcmd "$vcmd"; vrc=$?
      (( vrc == 0 )) && { rm -f "$vout"; halt done "verify passed: $vcmd"; }
      log "verify: exit $vrc"
      vnote+=$(printf '\n\n前のラウンドの終わりにドライバーが verify（%s）を実行しました: exit %s（124 は時間切れ）。出力の末尾:\n```\n%s\n```' \
              "$vcmd" "$vrc" "$(tail -n 40 "$vout")")
      recheck verify
    fi
    (( round > max )) && halt stopped:max-rounds "round $round > max $max"
    # No progress in 2 rounds in a row: the loop is not getting anywhere. Progress is a new
    # output of the progress command (a failing one counts as none), else a new HEAD.
    pcmd=$(fm "$F" progress) || pcmd=""
    if [[ -n $pcmd && $pcmd != none ]]; then
      if loopcmd "$pcmd"; then head=p$(cksum <"$vout" | tr ' ' -)
      else log "progress: exit $?; counted as no progress"; pfail=1 head=""; fi
    else
      pcmd="" head=$(git -C "$D" rev-parse HEAD 2>/dev/null) || head=""
    fi
    rm -f "$vout"
    if [[ -n $head ]] || (( pfail )); then
      local pr=0 ph="" same=0
      [[ -f "$STATE/$key.loop" ]] && read -r pr ph same <"$STATE/$key.loop"
      (( pfail )) && head=${ph:--}
      if ! [[ $pr =~ ^[0-9]+$ ]] || (( round <= pr )) || [[ $head != "$ph" ]]; then same=0
      elif (( ! waited )); then same=$((same + 1)); fi
      (( same >= 2 )) && halt stopped:no-progress "${pcmd:+progress ($pcmd) }${pcmd:-HEAD $head} unchanged for 2 rounds"
      echo "$round $head $same" >"$STATE/$key.loop"
    else
      echo "$round - 0" >"$STATE/$key.loop"
    fi
  else
    rm -f "$STATE/$key.loop"   # a plain handoff ends any loop in this terminal
  fi

  # 2. /clear. The SessionStart hook loads the note and touches <key>.loaded.
  #    Re-arm so a long wait (background agents) does not make the hook treat it as stale.
  #    Lazy agents in load mode consume it with the user's next prompt: keep it for a day.
  if (( lazy )) && [[ $mode == load ]]; then arm 1440; else arm 120; fi
  # hc send waits (~5s) for a turn to start, and /clear never starts one: don't block on it.
  rm -f "$STATE/$key.compacted"
  # Leftover text in the input box would turn "/clear" into part of a prompt: empty it first,
  # and send /clear again (twice at most) if it is still sitting in the box afterwards.
  local sender tries=0 sent
  send_clear() {
    clear_input || fail clear-input "input box could not be emptied (or is not on screen); no /clear"
    hc send "$T" "/clear" >/dev/null 2>&1 &
    sender=$! sent=0
    log "sent /clear"
  }
  clear_stuck() { input_box | grep -qF /clear; }
  retry_clear() {
    (( tries++ < 2 )) || fail clear-stuck "/clear stayed in the input box after 3 sends"
    log "/clear is still in the input box; emptying it and sending /clear again"
    send_clear
  }
  # A prompt sent by hand meanwhile is a new turn: let it end first.
  until quiet_input; do wait_reply; recheck "a new turn"; done
  send_clear

  if (( lazy )); then
    # The hook fires with the next prompt. Make sure /clear went through first.
    while :; do
      for i in $(seq 1 100); do kill -0 "$sender" 2>/dev/null || break; sleep 0.1; done
      if ! kill -0 "$sender" 2>/dev/null && ! wait "$sender"; then
        fail send-clear "send /clear failed"
      fi
      sleep 1
      clear_stuck || break
      retry_clear
    done
    [[ $mode == auto ]] || { log "load mode; the note loads with the next prompt; done"; exit 0; }
    sleep "${HERDR_HANDOFF_SETTLE:-0.5}"
  else
    # 3. Wait for the hook's signal (do not rely on hc wait: /clear may not report a turn end).
    for i in $(seq 1 600); do
      [[ -e "$STATE/$key.loaded" ]] && break
      if (( i % 10 == 0 )); then
        if (( !sent )); then
          if ! kill -0 "$sender" 2>/dev/null; then
            wait "$sender" || fail send-clear "send /clear failed"
            sent=1
          fi
        elif clear_stuck; then
          retry_clear
        fi
      fi
      sleep 0.1
    done
    if [[ ! -e "$STATE/$key.loaded" ]]; then
      fail not-loaded "note was not loaded within 60s (hook missing?); stop"
    fi
    rm -f "$STATE/$key.loaded"
    log "note loaded"
    [[ $mode == auto ]] || { log "load mode; done"; exit 0; }
    # 4. Let the input box settle, then send the auto prompt.
    sleep "${HERDR_HANDOFF_SETTLE:-0.5}"
  fi

  # Codex and Muse Code may still report the /clear (or a hook) as working for a moment.
  # Claude Code stays working while background agents run, and takes a prompt anyway.
  s=$(status)
  if (( lazy )); then
    for i in $(seq 1 150); do [[ $s == working ]] || break; sleep 0.2; s=$(status); done
  fi
  case "$s" in
    idle|done) ;;
    working) (( lazy )) && fail "status-$s" "status=$s after /clear; auto prompt not sent" ;;
    *) fail "status-$s" "status=$s after /clear; auto prompt not sent" ;;
  esac
  local prompt="${HERDR_HANDOFF_AUTO_PROMPT:-$DEFAULT_AUTO_PROMPT}"
  [[ -n $round && -z ${HERDR_HANDOFF_AUTO_PROMPT:-} ]] && prompt=$DEFAULT_LOOP_PROMPT
  prompt=${prompt//\{file\}/$F}
  prompt=${prompt//\{round\}/$round}
  prompt=${prompt//\{max\}/${max:-}}
  prompt=${prompt//\{compacted\}/$STATE/$key.compacted}
  # Keep the arm on these failures: the next prompt typed by hand still loads the note.
  fail_keep() { log "$2"; report "$T" "failed:$1" "$2 ($F)"; exit 1; }
  if ! quiet_input; then
    log "a prompt was sent by hand after /clear; auto prompt not sent"
    report "$T" skipped:user-prompt "a prompt was sent by hand after /clear; auto prompt not sent ($F)"
    exit 0
  fi
  clear_input || fail_keep clear-input "input box could not be emptied; auto prompt not sent"
  local t0 tries=0 out head; t0=$(turn)
  new_turn() { local n; n=$(turn); [[ $n =~ ^[0-9]+$ && $t0 =~ ^[0-9]+$ ]] && (( n > t0 )); }
  # Still in the box: the prompt's first characters, or the chip a long paste becomes.
  head=${prompt:0:24}
  in_box() { local b; b=$(input_box); [[ $b == *"$head"* || $b == *"[Pasted"* ]]; }
  out=$(hc send "$T" "$prompt$vnote" --json 2>/dev/null) || fail_keep send-prompt "send auto prompt failed"
  # hc saw the turn start, or a new turn: it went in. Otherwise, if the prompt is still in
  # the box, Enter, then one more clean send. Not in the box is taken as sent: a prompt is
  # never sent twice.
  while [[ $(jq -r '.started // empty' <<<"$out" 2>/dev/null) != true ]] && ! new_turn; do
    sleep 1
    new_turn && break
    in_box || { log "no new turn seen, prompt not in the input box: taken as sent"; break; }
    case $((++tries)) in
      1) log "auto prompt still in the input box; pressing Enter"; hcq keys "$T" enter >/dev/null ;;
      2) log "auto prompt still in the input box; emptying it and sending again"
         clear_input noesc || fail_keep clear-input "input box could not be emptied; auto prompt not sent"
         out=$(hc send "$T" "$prompt$vnote" --json 2>/dev/null) || fail_keep send-prompt "send auto prompt failed" ;;
      *) fail_keep prompt-stuck "auto prompt stayed in the input box" ;;
    esac
    sleep 2
  done
  log "sent auto prompt"
  [[ -n $round ]] && hcq label "$T" "handoff.round=$round/$max" >/dev/null
  if (( lazy )); then
    for i in $(seq 1 300); do [[ -e "$STATE/$key.loaded" ]] && break; sleep 0.2; done
    if [[ -e "$STATE/$key.loaded" ]]; then rm -f "$STATE/$key.loaded"; log "note loaded; done"
    else fail not-loaded "note was not loaded with the auto prompt (hook missing?)"; fi
  fi
}

# Stop hook: the main reply has ended. Signal the driver if a reload is armed here.
# Run the note of a loop that stopped (waiting_on, STOP, ...) again in terminal $1: same note,
# same round, waiting_on taken as answered by $2 (added to the prompt).
cmd_resume() {
  local t="${1:?usage: resume <terminal> [answer]}" key="hc-$1" f d
  [[ -f "$STATE/$key.halted" ]] || die "no stopped loop in terminal $t"
  { read -r f; read -r d; } <"$STATE/$key.halted"
  [[ -s $f ]] || die "note missing: $f"
  have hc && have jq || die "resume needs hc and jq"
  lock_held "$key" && die "a handoff driver is already running in $t"
  rm -f "$STATE/$key.halted" "$STATE/$key.loaded" "$STATE/$key.stopped"
  printf '%s\n' "${2:-}" >"$STATE/$key.answer"
  printf '%s\n%s\n%s\n%s\n%s\n' auto "$f" 120 "" "$d" >"$STATE/$key.pending"
  (cd "${d:-.}" && detach "$0" run "$t" auto "$f") || die "failed to detach"
  echo launched
}

cmd_stop() {
  local input key; input=$(cat)
  key=$(hook_slot "$input")
  [[ -n $key && -f "$STATE/$key.pending" ]] && touch "$STATE/$key.stopped"
  exit 0
}

# SessionStart hook (matcher "compact"): in a looping slot, flag the compaction for the
# round's next break and say so in the new context.
cmd_compacted() {
  local input key; input=$(cat)
  key=$(loop_slot "$input")
  [[ -n $key ]] || exit 0
  LOGTAG=$key
  touch "$STATE/$key.compacted"
  log "hook: compacted"
  command -v jq >/dev/null || exit 0
  jq -n --arg ctx "コンテキストが要約されました（$STATE/$key.compacted）。handoff-loop の次の区切りで herdr-handoff:handoff-loop スキルを呼んで引き継いでください。" \
    '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
}

# StopFailure hook: the turn ended on an API error (rate limit, ...). In a looping slot,
# record it and report it; nothing restarts the turn.
cmd_stop_failure() {
  local input key err; input=$(cat)
  key=$(loop_slot "$input")
  [[ -n $key ]] || exit 0
  LOGTAG=$key
  err=$(jq -r '.error // "unknown"' 2>/dev/null <<<"$input")
  printf '%s\n' "$input" >"$STATE/$key.failure"
  log "hook: turn stopped by an API error: $err"
  report "${key#hc-}" "stopped:$err" "turn stopped by an API error: $err ($(jq -r '.error_details // .last_assistant_message // ""' 2>/dev/null <<<"$input"))"
  exit 0
}

# SessionStart hook (matcher "clear"). Reads the hook JSON on stdin; prints hook JSON.
cmd_session_start() {
  local input key; input=$(cat)
  key=$(hook_slot "$input")
  [[ -n $key ]] || exit 0
  LOGTAG=$key
  local p="$STATE/$key.pending"
  [[ -f "$p" ]] || exit 0
  local mode file ttl app me
  { read -r mode; read -r file; read -r ttl; read -r app; } <"$p"
  [[ $ttl =~ ^[0-9]+$ ]] || ttl=120
  # Ignore stale arms (default: older than 2 hours).
  if [[ -n $(find "$p" -mmin "+$ttl" 2>/dev/null) ]]; then rm -f "$p"; exit 0; fi
  # An arm made for another agent (e.g. it was quit and another started in this terminal).
  me=$(hook_app)
  if [[ -n $app && -n $me && $app != "$me" ]]; then
    log "hook: arm for $app ignored by $me; dropped"; rm -f "$p"; exit 0
  fi
  rm -f "$p"
  [[ -s "$file" ]] || { log "hook: note missing: $file"; exit 0; }
  command -v jq >/dev/null || { log "hook: jq not found"; exit 0; }

  local how
  if [[ $mode == auto ]]; then
    how='続行の指示（引継書からゴールを設定して実行）が届いたら、それに従ってください。届くまでは作業を始めないでください。'
  else
    how='引継書を読み込んだだけの状態です。ユーザーの指示に従い、指示があるまで作業を始めないでください。'
  fi
  local ctx
  ctx=$(printf '前の会話からの引継書（%s）を読み込みました。%s\n\n<handoff path="%s">\n%s\n</handoff>' \
        "$file" "$how" "$file" "$(cat "$file")")
  jq -n --arg ctx "$ctx" --arg msg "引継書を読み込みました: $file" \
    '{systemMessage: $msg, hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
  touch "$STATE/$key.loaded"
  log "hook: loaded mode=$mode file=$file"
}

case "${1:-}" in
  path)  shift; cmd_path "$@" ;;
  start) shift; cmd_start "$@" ;;
  run)   shift; cmd_run "$@" ;;
  session-start) shift; cmd_session_start "$@" ;;
  stop)  shift; cmd_stop "$@" ;;
  resume) shift; cmd_resume "$@" ;;
  compacted) shift; cmd_compacted "$@" ;;
  stop-failure) shift; cmd_stop_failure "$@" ;;
  *) sed -n '2,43p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
