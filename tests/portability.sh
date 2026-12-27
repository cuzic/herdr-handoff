#!/usr/bin/env bash
# Lock, replace, detach and timeout behaviour of scripts/hc-handoff.sh, against a fake hc.
#
#   tests/portability.sh                        run with /bin/bash (3.2 on macOS)
#   BASH_UNDER_TEST=/path/bash tests/portability.sh
#
# Each mode runs with a PATH that holds only the commands listed below, so the ones a mode
# leaves out are really not found:
#   native      flock, setsid, timeout, realpath as the host has them (skipped without them)
#   bare        none of those, and no /proc
#   bare-nohup  bare, and no perl either
# The bare modes only hide commands and /proc, as stock macOS lacks them. ps, find, sed and
# bash stay the host's, so BSD and bash 3.2 behaviour is tested only by running this on a Mac
# (CI does, on macos-latest).
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd -P)/scripts/hc-handoff.sh"
BASH_UT="${BASH_UNDER_TEST:-/bin/bash}"
COMMON="true env awk cat sed grep head tail tr cut cksum ps date sleep mkdir rmdir rm touch basename dirname find seq jq"
WORK=$(mktemp -d) || exit 1
WORK=$(cd "$WORK" && pwd -P)
ORIG_PATH=$PATH
PIDS=()      # processes this test started
FAILS=0

cleanup() {
  local p f
  PATH=$ORIG_PATH
  for f in "$WORK"/*/handoffs/.state/*.pid; do
    [[ -f $f ]] && PIDS+=("$(cat "$f")")
  done
  for p in ${PIDS[@]+"${PIDS[@]}"}; do
    # Only what is still ours: a driver from $WORK, or one of our sleeps.
    case "$(ps -ww -o command= -p "$p" 2>/dev/null)" in
      *"$WORK"*|"sleep 600") kill "$p" 2>/dev/null ;;
    esac
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

ok()   { echo "  ok   $*"; }
fail() { echo "  FAIL $*"; FAILS=$((FAILS + 1)); [[ -f $LOG ]] && tail -n 5 "$LOG" | sed 's/^/       | /'; }
check() { local what=$1; shift; if "$@"; then ok "$what"; else fail "$what"; fi; }

alive() { kill -0 "$1" 2>/dev/null; }
dead()  { ! alive "$1"; }
# wait_for <command...>: up to 8 s.
wait_for() { local i; for i in $(seq 1 80); do "$@" && return 0; sleep 0.1; done; return 1; }
driver_pid() { cat "$STATE/hc-t1.pid" 2>/dev/null; }
new_driver() { local p; p=$(driver_pid); [[ -n $p && $p != "$1" ]] && alive "$p"; }
logged() { grep -q -- "$1" "$LOG" 2>/dev/null; }
sent()   { grep -q -- "$1" "$FAKE/sent" 2>/dev/null; }

make_path() {  # make_path <dir> <command...>
  local d=$1 c p; shift
  mkdir -p "$d"
  for c in "$@"; do
    p=$(PATH=$ORIG_PATH type -P "$c") || continue
    # The perl macOS ships, not one installed over it.
    [[ $c == perl && -x /usr/bin/perl ]] && p=/usr/bin/perl
    ln -s "$p" "$d/$c"
  done
  ln -s "$BASH_UT" "$d/bash"
  cat >"$d/hc" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  get)
    if rm "$FAKE/hang-once" 2>/dev/null; then exec sleep 30; fi
    case "$2" in
      t1) pid=$FAKE_PID ;;
      other) pid=$FAKE_OTHER_PID ;;
      *) exit 3 ;;
    esac
    printf '{"status":{"state":"%s","app":"claude-code"},"agent":"claude-code","pid":%s,"turn":%s}\n' \
      "$(cat "$FAKE/status")" "$pid" "$(grep -c "" "$FAKE/sent")" ;;
  send) printf '%s\n' "$3" >>"$FAKE/sent" ;;
  read) printf '────────────\n\xe2\x9d\xaf \n────────────\n' ;;
  ls) echo '{"terminals":[]}' ;;
esac
EOF
  chmod +x "$d/hc"
}

hh() { "$BASH_UT" "$SCRIPT" "$@"; }
start() { hh start "${1:-load}" "$NOTE" 2>&1; }

run_mode() {
  local mode=$1 cmds=$COMMON proc=/proc
  case $mode in
    native) cmds="$COMMON flock setsid timeout realpath" ;;
    bare) cmds="$COMMON perl"; proc="$WORK/no-proc" ;;
    bare-nohup) cmds="$COMMON nohup"; proc="$WORK/no-proc" ;;
  esac
  echo "== $mode"

  local base="$WORK/$mode" p1 p2 p3 out c i t0 n sleeper
  mkdir -p "$base/proj" "$base/handoffs" "$base/fake"
  make_path "$base/bin" $cmds
  export PATH="$base/bin" HOME="$base" FAKE="$base/fake" FAKE_PID=$$ HERDR_HANDOFF_PROC="$proc"
  export HERDR_HANDOFF_DIR="$base/handoffs" HERDR_HANDOFF_SETTLE=0.1 HC_TERMINAL_ID=t1
  STATE="$base/handoffs/.state" LOG="$base/handoffs/.hc-handoff.log" NOTE="$base/note.md"
  printf '# note\nbody\n' >"$NOTE"
  echo working >"$FAKE/status"
  : >"$FAKE/sent"
  cd "$base/proj" || exit 1
  sleep 600 & sleeper=$!; PIDS+=("$sleeper")
  export FAKE_OTHER_PID=$sleeper

  if [[ $mode != native ]]; then
    for c in flock setsid timeout gtimeout realpath; do
      command -v "$c" >/dev/null 2>&1 && fail "$c is still visible"
    done
  fi

  # Detached start.
  out=$(start)
  check "start launches a driver ($out)" test "$out" = launched
  check "driver is running" wait_for new_driver ""
  p1=$(driver_pid)
  check "driver is in its own process group" \
    test "$(ps -o pgid= -p "$p1" | tr -d ' ')" = "$p1"
  check "driver reached its wait loop" wait_for logged "start mode=load"

  # A second driver for the same terminal is refused.
  out=$(hh run t1 load "$NOTE" 2>&1)
  check "second driver is refused" test $? -ne 0
  check "refusal is logged" logged "already running"
  check "first driver survives it" alive "$p1"

  # A new handoff replaces the waiting driver.
  out=$(start)
  check "second start launches ($out)" test "$out" = launched
  check "new driver is running" wait_for new_driver "$p1"
  check "previous driver is stopped" wait_for dead "$p1"
  p2=$(driver_pid)

  # A lock left by a killed driver is reclaimed.
  kill -9 "$p2"; wait_for dead "$p2"
  # (with flock, the dead driver's sleep keeps the descriptor for a moment)
  out=$(start)
  check "start after kill -9 ($out)" test "$out" = launched
  check "stale lock is reclaimed" wait_for new_driver "$p2"
  p3=$(driver_pid)
  kill "$p3"; wait_for dead "$p3"; sleep 2

  if [[ $mode != native ]]; then
    # A stale lock whose pid now belongs to something else: reclaim, do not kill it.
    mkdir -p "$STATE/hc-t1.lockd"; : >"$STATE/hc-t1.lockd/$sleeper"
    out=$(start)
    check "start with a reused pid in the lock ($out)" test "$out" = launched
    check "driver takes over" wait_for new_driver "$p3"
    check "unrelated process is not killed" alive "$sleeper"
    p3=$(driver_pid)
    kill "$p3"; wait_for dead "$p3"; sleep 2
  fi

  # Drivers started at the same moment: exactly one gets the slot.
  local racers=()
  for i in 1 2 3 4 5 6; do
    hh run t1 load "$NOTE" >/dev/null 2>&1 &
    racers+=("$!"); PIDS+=("$!")
  done
  sleep 1.5
  n=0
  for i in "${racers[@]}"; do alive "$i" && n=$((n + 1)); done
  check "one of 6 simultaneous drivers holds the lock (got $n)" test "$n" -eq 1
  for i in "${racers[@]}"; do kill "$i" 2>/dev/null; done
  for i in "${racers[@]}"; do wait "$i" 2>/dev/null; done
  sleep 2

  # Whole cycle: Stop hook, /clear, SessionStart hook, auto prompt.
  : >"$FAKE/sent"
  out=$(start auto)
  check "auto start ($out)" test "$out" = launched
  check "auto driver is waiting" wait_for logged "start mode=auto"
  p1=$(driver_pid)
  printf '{"cwd":"%s"}' "$PWD" | hh stop
  check "/clear is sent" wait_for sent '^/clear$'
  echo idle >"$FAKE/status"
  out=$(printf '{"cwd":"%s"}' "$PWD" | hh session-start)
  check "SessionStart hook returns the note" grep -q additionalContext <<<"$out"
  check "auto prompt is sent" wait_for sent "$NOTE"
  check "driver exits" wait_for dead "$p1"
  check "lock is released" test ! -d "$STATE/hc-t1.lockd"

  # A hanging hc is cut off.
  echo working >"$FAKE/status"
  : >"$FAKE/hang-once"
  t0=$(date +%s)
  out=$(HERDR_HANDOFF_HC_TIMEOUT=1 hh start load "$NOTE" 2>&1)
  check "start with a hanging hc ($out)" test "$out" = launched
  check "it returned within the timeout" test $(($(date +%s) - t0)) -le 8
  wait_for new_driver "$p1"; p2=$(driver_pid)
  kill "$p2"; wait_for dead "$p2"; sleep 2

  # HC_TERMINAL_ID stripped from the script but present in a parent (Muse Code).
  out=$(HC_TERMINAL_ID=t1 "$BASH_UT" -c 'env -u HC_TERMINAL_ID "$0" "$1" start load "$2"; :' \
        "$BASH_UT" "$SCRIPT" "$NOTE" 2>&1)
  check "terminal is found through a parent process ($out)" test "$out" = launched
  wait_for new_driver "$p2"; p3=$(driver_pid)
  kill "$p3"; wait_for dead "$p3"

  # An ID naming someone else's terminal is not trusted (Codex's shared daemon).
  out=$(HC_TERMINAL_ID=other hh start load "$NOTE" 2>&1)
  check "foreign terminal ID is rejected ($out)" grep -q 'armed (no hc)' <<<"$out"

  kill "$sleeper" 2>/dev/null
  export PATH=$ORIG_PATH
}

echo "bash under test: $("$BASH_UT" --version | head -n1)"
if command -v flock >/dev/null && command -v setsid >/dev/null; then ( run_mode native; exit "$FAILS" ); FAILS=$?
else echo "== native: skipped (no flock/setsid here)"; fi
total=$FAILS
for m in bare bare-nohup; do
  ( FAILS=0; run_mode "$m"; exit "$FAILS" ); total=$((total + $?))
done
(( total == 0 )) && echo PASS || echo "FAILED: $total"
exit $(( total > 0 ))
