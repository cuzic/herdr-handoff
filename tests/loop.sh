#!/usr/bin/env bash
# Loop decisions, failure reports and the prompt after /clear, against a fake hc. The driver
# (`run`) is started directly; the test plays the Stop and SessionStart hooks.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd -P)/scripts/hc-handoff.sh"
BASH_UT="${BASH_UNDER_TEST:-/bin/bash}"
W=$(mktemp -d); W=$(cd "$W" && pwd -P); trap 'rm -rf "$W"' EXIT
F="$W/fake"; S="$W/h/.state"; mkdir -p "$F" "$S" "$W/proj"
cat >"$W/hc" <<H
#!$BASH_UT
case \$1 in
  get) printf '{"status":{"state":"%s","app":"claude-code"},"agent":"claude-code","pid":999999999}\n' "\$(cat "$F/status")" ;;
  send) printf '%s\n' "\$3" >>"$F/sent" ;;
  label) shift 2; printf '%s\n' "\$@" >>"$F/labels" ;;
  ls) echo '{"terminals":[]}' ;;
esac
H
chmod +x "$W/hc"
export PATH="$W:$PATH" HOME="$W" HERDR_HANDOFF_DIR="$W/h" HERDR_HANDOFF_SETTLE=0 \
       HERDR_HANDOFF_NOTIFY="printf '%s\n' \"\$1\" >>'$F/notified'"
git -C "$W/proj" init -q && git -C "$W/proj" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 1
fail=0; check() { [[ $2 == "$3" ]] || { echo "FAIL $1: got '$2' want '$3'"; fail=1; }; }
has() { grep -qF -- "$2" "$F/$1" 2>/dev/null && echo y; }

note() {  # note <round> <max> <verify> [waiting_on]
  printf -- '---\nround: %s   # next\nmax: %s\ngoal: g\ndone_when: d\nverify: %s\nwaiting_on: %s\n---\n# 引継書: t\n' \
    "$1" "$2" "$3" "${4:-none}" >"$W/n.md"
}
# cycle [status]: one handoff of $W/n.md in terminal t1; returns the driver's exit code.
cycle() {
  : >"$F/sent"; : >"$F/labels"; : >"$F/notified"; echo "${1:-done}" >"$F/status"
  printf 'auto\n%s\n120\nclaude-code\n%s\n' "$W/n.md" "$W/proj" >"$S/hc-t1.pending"
  touch "$S/hc-t1.stopped"
  ( cd "$W/proj" && "$BASH_UT" "$SCRIPT" run t1 auto "$W/n.md" ) & local d=$! i
  for i in $(seq 1 100); do
    grep -qx /clear "$F/sent" 2>/dev/null && { touch "$S/hc-t1.loaded"; break; }
    kill -0 $d 2>/dev/null || break; sleep 0.1
  done
  wait $d
}

# start validates a loop note's front matter.
printf -- '---\nround: 2\nmax: 3\n---\n# 引継書: t\n' >"$W/bad.md"
out=$(cd "$W/proj" && "$BASH_UT" "$SCRIPT" start auto "$W/bad.md" 2>&1)
check "start rejects incomplete front matter" "$(grep -c 'lacks: goal done_when verify waiting_on' <<<"$out")" 1

# Round 2, verify fails: /clear, loop prompt with the verify output; working is no obstacle.
note 2 3 'echo nope; exit 3'; cycle working; rc=$?
check "verify fail: driver ok" $rc 0
check "verify fail: /clear sent" "$(has sent /clear)" y
check "loop prompt" "$(has sent 'handoff-loop のラウンド 2/3')" y
check "verify output in prompt" "$(has sent 'exit 3')$(has sent nope)" yy
check "prompt names the slot's compacted flag" "$(has sent "$S/hc-t1.compacted")" y
check "round label" "$(has labels handoff.round=2/3)" y

# Round 3, same HEAD: 1 round without progress is allowed.
note 3 3 none; cycle; check "1 idle round continues" "$(has sent /clear)" y
# Round 4 > max 3.
note 4 3 none; cycle; check "max: no /clear" "$(has sent /clear)" ""
check "max: label" "$(has labels handoff=stopped:max-rounds)" y
check "max: notified" "$(has notified 'round 4 > max 3')" y

# No commit for 2 rounds in a row (rounds 2→3→4 on one HEAD).
rm -f "$S/hc-t1.loop"
for r in 2 3; do note $r 9 none; cycle; done
note 4 9 none; cycle; check "no progress: stopped" "$(has labels handoff=stopped:no-progress)" y
git -C "$W/proj" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 2
note 2 9 none; cycle; note 3 9 none; cycle
git -C "$W/proj" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 3
note 4 9 none; cycle; check "a commit resets the count" "$(has sent /clear)" y

note 5 9 none 'ユーザーの判断'; cycle; check "waiting_on stops" "$(has labels handoff=stopped:waiting)" y
note 5 9 none; touch "$W/h/STOP.t1"; cycle; check "STOP.<terminal> stops" "$(has labels handoff=stopped:stop-file)" y
rm "$W/h/STOP.t1"
note 5 9 'true'; cycle; check "verify pass: no /clear" "$(has sent /clear)" ""
check "verify pass: done" "$(has labels handoff=done)" y
note 10 09 "grep -q 'a #b' \"$W/v\""; echo 'a #b' >"$W/v"; cycle
check "verify as written, before max; 09 is decimal" "$(has labels handoff=done)" y
note 10 09 none; cycle; check "10 > 09" "$(has labels handoff=stopped:max-rounds)" y

# Failures are labelled and notified.
printf '# 引継書: plain\n' >"$W/n.md"; cycle error; rc=$?
check "error: exit 1" $rc 1
check "error: label" "$(has labels handoff=failed:status-error)" y
echo "2 - 0" >"$S/hc-t1.loop"; note 2 9 none; cycle error
check "a failure ends the loop marker" "$([[ -f $S/hc-t1.loop ]] && echo y)" ""
printf '# 引継書: plain\n' >"$W/n.md"
check "error: notified" "$(has notified 'status=error')" y
# A plain note gets the default prompt, which no longer claims the note is loaded.
cycle; check "plain: auto prompt" "$(has sent 'がコンテキストに読み込まれていなければ')" y

# Hooks in a looping terminal: compaction flags the slot, an API error is reported.
hook() { echo "{\"cwd\":\"$W/proj\",\"error\":\"rate_limit\"}" | HC_TERMINAL_ID=t1 "$BASH_UT" "$SCRIPT" "$1"; }
: >"$F/labels"; : >"$F/notified"; rm -f "$S"/hc-t1.*
check "no loop: compacted is a no-op" "$(hook compacted)" ""
echo "2 - 0" >"$S/hc-t1.loop"
check "compacted: context" "$(hook compacted | grep -c additionalContext)" 1
check "compacted: flag" "$([[ -f $S/hc-t1.compacted ]] && echo y)" y
hook stop-failure
check "stop-failure: label" "$(has labels handoff=stopped:rate_limit)" y
check "stop-failure: recorded" "$(has ../h/.state/hc-t1.failure rate_limit)" y

(( fail )) || echo PASS
exit $fail
