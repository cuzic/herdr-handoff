#!/usr/bin/env bash
# Loop decisions, failure reports and the prompt after /clear, against a fake hc. The driver
# (`run`) is started directly; the test plays the Stop and SessionStart hooks.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd -P)/scripts/hc-handoff.sh"
BASH_UT="${BASH_UNDER_TEST:-/bin/bash}"
W=$(mktemp -d); W=$(cd "$W" && pwd -P); trap 'rm -rf "$W"' EXIT
F="$W/fake"; S="$W/h/.state"; mkdir -p "$F" "$S" "$W/proj"
# The input box is $F/box: ctrl+u empties it, enter submits it, a paste onto leftovers (or
# the one send after $F/eat-once) stays in it. A prompt that goes in starts a turn.
cat >"$W/hc" <<H
#!$BASH_UT
B="$F/box"; N="$F/turn"
inc() { echo \$(( \$(cat "\$N" 2>/dev/null || echo 0) + 1 )) >"\$N"; }
case \$1 in
  get) printf '{"status":{"state":"%s","app":"claude-code"},"agent":"claude-code","pid":999999999,"turn":%s}\n' \
         "\$(cat "$F/status")" "\$(cat "\$N" 2>/dev/null || echo 0)" ;;
  read) printf '\xe2\x9d\xaf an old message /clear\n\n'
        [[ -e "$F/noprompt" ]] || printf '────────────\n\xe2\x9d\xaf %s\n────────────\nfooter\n' "\$(cat "\$B" 2>/dev/null)" ;;
  keys) shift 2; printf '%s\n' "\$*" >>"$F/keys"
        for k; do case \$k in
          ctrl+u) : >"\$B" ;;
          enter) [[ -s \$B ]] && { cat "\$B" >>"$F/sent"; echo >>"$F/sent"; : >"\$B"; inc; } ;;
        esac; done ;;
  send) if [[ -s \$B ]] || rm "$F/eat-once" 2>/dev/null; then printf '%s' "\$3" >>"\$B"
        else printf '%s\n' "\$3" >>"$F/sent"; [[ \$3 == /clear ]] || inc; fi ;;
  label) shift 2; printf '%s\n' "\$@" >>"$F/labels" ;;
  ls) echo '{"terminals":[]}' ;;
esac
H
chmod +x "$W/hc"
export PATH="$W:$PATH" HOME="$W" HERDR_HANDOFF_DIR="$W/h" HERDR_HANDOFF_SETTLE=0 \
       HERDR_HANDOFF_TYPING_POLL=0.1 HERDR_HANDOFF_TYPING_IDLE=1 \
       HERDR_HANDOFF_NOTIFY="printf '%s\n' \"\$1\" >>'$F/notified'"
git -C "$W/proj" init -q && git -C "$W/proj" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 1
fail=0; check() { [[ $2 == "$3" ]] || { echo "FAIL $1: got '$2' want '$3'"; fail=1; }; }
has() { grep -qF -- "$2" "$F/$1" 2>/dev/null && echo y; }

note() {  # note <round> <max> <verify> [waiting_on] [more front matter lines]
  printf -- '---\nround: %s   # next\nmax: %s\ngoal: g\ndone_when: d\nverify: %s\nwaiting_on: %s\n%s---\n# 引継書: t\n' \
    "$1" "$2" "$3" "${4:-none}" "${5:+$5
}" >"$W/n.md"
}
# cycle [status]: one handoff of $W/n.md in terminal t1; returns the driver's exit code.
cycle() {
  : >"$F/sent"; : >"$F/labels"; : >"$F/notified"; : >"$F/keys"; echo "${1:-done}" >"$F/status"
  printf 'auto\n%s\n120\nclaude-code\n%s\n' "$W/n.md" "$W/proj" >"$S/hc-t1.pending"
  touch "$S/hc-t1.stopped"
  ( cd "$W/proj" && "$BASH_UT" "$SCRIPT" run t1 auto "$W/n.md" ) & local d=$! i
  for i in $(seq 1 300); do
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

# progress: replaces HEAD; same output (or a failing command) twice in a row stops.
rm -f "$S/hc-t1.loop"; echo a >"$W/p"
for r in 2 3; do note $r 9 none none "progress: cat '$W/p'"; cycle; done
git -C "$W/proj" -c user.name=t -c user.email=t@t commit -q --allow-empty -m p
note 4 9 none none "progress: cat '$W/p'"; cycle
check "progress unchanged: stopped despite a commit" "$(has notified 'progress (cat')" y
for r in 2 3; do note $r 9 none none "progress: cat '$W/p'"; cycle; done
echo b >"$W/p"; note 4 9 none none "progress: cat '$W/p'"; cycle
check "new progress output continues" "$(has sent /clear)" y
rm -f "$S/hc-t1.loop"
for r in 2 3 4; do note $r 9 none none 'progress: exit 1'; cycle; done
check "failing progress counts as none" "$(has labels handoff=stopped:no-progress)" y

# wait_until: polled until it passes; a round that waited does not count as no progress.
export HERDR_HANDOFF_WAIT_INTERVAL=0.2
rm -f "$S/hc-t1.loop" "$W/go"; note 2 9 none; cycle
( sleep 1; touch "$W/go" ) & note 3 9 none none "wait_until: test -e '$W/go'"; cycle
check "wait_until: waited, then /clear" "$(has labels handoff=waiting)$(has sent /clear)" yy
check "wait_until: label cleared" "$(sed -n '/^handoff=waiting$/,$p' "$F/labels" | grep -c '^handoff=$')" 1
note 4 9 none; cycle; check "a waited round is not counted" "$(has sent /clear)" y
HERDR_HANDOFF_WAIT_MAX=0 note 5 9 none none 'wait_until: false'; HERDR_HANDOFF_WAIT_MAX=0 cycle
check "wait_until: timeout stops" "$(has labels handoff=stopped:wait-timeout)$(has sent /clear)" y
unset HERDR_HANDOFF_WAIT_INTERVAL

# A stop says goal, waiting_on and the last heading; resume runs the note with the answer.
note 5 9 none 'ユーザーの判断'; cycle
check "notify summary" "$(has notified 'goal: g; waiting_on: ユーザーの判断; last: 引継書: t')" y
: >"$F/sent"; echo done >"$F/status"
"$BASH_UT" "$SCRIPT" resume t1 'A にする' >/dev/null
for i in $(seq 1 100); do grep -qx /clear "$F/sent" && { touch "$S/hc-t1.loaded"; break; }; sleep 0.1; done
for i in $(seq 1 100); do grep -q 'オーナーの回答: A にする' "$F/sent" && break; sleep 0.1; done
check "resume: answer in the prompt" "$(has sent 'オーナーの回答: A にする')" y
check "resume: the same round" "$(has sent 'ラウンド 5/9')" y
check "resume: nothing to resume now" "$("$BASH_UT" "$SCRIPT" resume t1 2>&1 | grep -c 'no stopped loop')" 1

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

# Input box: leftovers are emptied before /clear and the prompt; a stuck /clear or prompt is
# sent again; no prompt line on screen stops before /clear.
printf '# 引継書: plain\n' >"$W/n.md"
printf 'garbage' >"$F/box"; cycle
check "leftovers emptied before /clear" "$(head -n1 "$F/sent")" /clear
check "no esc twice in a row" "$(grep -c 'esc esc' "$F/keys")" 0
: >"$F/eat-once"; cycle
check "/clear stuck in the box: sent again" "$(grep -c 'still in the input box; emptying it and sending /clear again' "$W/h/.hc-handoff.log")" 1
check "/clear stuck: prompt still sent" "$(has sent 'がコンテキストに読み込まれていなければ')" y
( sleep 0.5; while ! grep -qx /clear "$F/sent" 2>/dev/null; do sleep 0.1; done; : >"$F/eat-once" ) &
cycle
check "prompt left in the box: Enter" "$(grep -c 'auto prompt still in the input box; pressing Enter' "$W/h/.hc-handoff.log")" 1
check "prompt left in the box: sent once" "$(grep -c 'がコンテキストに読み込まれていなければ' "$F/sent")" 1
: >"$F/noprompt"; cycle; rc=$?; rm "$F/noprompt"
check "no input box: no /clear" "$rc$(has sent /clear)" 1
check "no input box: label" "$(has labels handoff=failed:clear-input)" y

# typist <log text> [turn]: once the driver logs <log text>, type 8 characters, then (with a
# turn number) send them.
typist() {
  local n; n=$(wc -l <"$W/h/.hc-handoff.log")
  until tail -n +$((n + 1)) "$W/h/.hc-handoff.log" | grep -qF "$1"; do sleep 0.05; done
  for c in a b c d e f g h i j k l m n o p q r s t; do sleep 0.05; printf %s "$c" >>"$F/box"; done
  [[ -z ${2:-} ]] || { : >"$F/box"; echo "$2" >"$F/turn"; }
}
# Someone typing: /clear waits until they stop, and what was typed is kept before it is wiped.
: >"$F/box"; typist 'reply ended' & cycle; wait $!
check "typing: waited" "$(grep -c 'someone is typing' "$W/h/.hc-handoff.log")" 1
check "typing: /clear after" "$(has sent /clear)" y
check "typing: draft kept" "$(has ../h/.cleared-input abcdefghijklmnopqrst)" y
# They send it: that turn ends first, then /clear.
: >"$F/box"; typist 'reply ended' 99 & cycle; wait $!
check "sent by hand: waited for that turn" "$(grep -c 'a turn started while checking the input box' "$W/h/.hc-handoff.log")" 1
check "sent by hand: /clear after" "$(has sent /clear)" y
# A prompt sent by hand right after /clear: no auto prompt on top of it.
: >"$F/box"; typist 'note loaded' 200 & cycle; wait $!
check "prompt by hand after /clear: no auto prompt" "$(has sent 'がコンテキストに読み込まれていなければ')" ""
check "prompt by hand after /clear: label" "$(has labels handoff=skipped:user-prompt)" y

(( fail )) || echo PASS
exit $fail
