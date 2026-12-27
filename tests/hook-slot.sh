#!/usr/bin/env bash
# Which armed handoff a hook takes, against a fake hc. An arm made after `cd` elsewhere is
# taken by its own terminal, never by another terminal through the directory fallback.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd -P)/scripts/hc-handoff.sh"
BASH_UT="${BASH_UNDER_TEST:-/bin/bash}"
W=$(mktemp -d); W=$(cd "$W" && pwd -P); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/.state" "$W/proj/a" "$W/proj/b"; echo '# x' >"$W/n.md"
# Only these commands, so the host's real hc is never found.
for c in env cat sed grep head tr cut cksum ps date mkdir rm touch basename find timeout jq; do
  p=$(command -v "$c") && ln -s "$p" "$W/bin/$c"
done
# t8w: hc cannot see its process (owns_terminal: cannot tell, so trusted). Others: gone.
# ls: terminal X, working, started in $W/proj (a parent of every hook cwd below).
cat >"$W/bin/hc" <<H
#!$BASH_UT
case \$1 in
  get) [[ \$2 == t8w ]] && { echo '{"pid":999999999}'; exit 0; }
       [[ \$2 == old ]] && { echo '{"pid":999999999,"state":"finished"}'; exit 0; }; exit 3 ;;
  ls)  echo '{"terminals":[{"address":"X","cwd":"$W/proj","status":"working","state":"live","agent":"claude-code"}]}' ;;
esac
H
chmod +x "$W/bin/hc"
run() { echo "{\"cwd\":\"$W/proj/a\"}" | env -i PATH="$W/bin" HOME="$W" HERDR_HANDOFF_DIR="$W" ${1:+HC_TERMINAL_ID=$1} "$BASH_UT" "$SCRIPT" "${@:2}" >/dev/null; }
arm() { printf 'load\n%s\n120\n\n%s\n' "$W/n.md" "$W/proj/b" >"$W/.state/hc-$1.pending"; }
has() { [[ -f $W/.state/$1 ]] && echo y; }
fail=0; check() { [[ $2 == "$3" ]] || { echo "FAIL $1: got '$2'"; fail=1; }; }

arm t8w; run t8w stop;          check "own arm, other cwd: stop"  "$(has hc-t8w.stopped)" y
arm t8w; run t8w session-start; check "own arm, other cwd: load"  "$(has hc-t8w.loaded)" y
rm -f "$W"/.state/*; : >"$W/.hc-handoff.log"
arm X; run gone stop;           check "foreign arm not taken by directory" "$(has hc-X.stopped)" ""
check "ignored arm logged" "$(grep -c 'armed slot(s) .*hc-X ignored' "$W/.hc-handoff.log")" 1
rm -f "$W"/.state/*; arm X; touch -t 202001010000 "$W/.state/hc-X.pending"; : >"$W/.hc-handoff.log"
run gone stop;                  check "stale arm skipped quietly" "$(cat "$W/.hc-handoff.log")" ""
rm -f "$W"/.state/*; printf 'load\n%s\n120\n\n%s\n' "$W/n.md" "$W/proj/a" >"$W/.state/hc-X.pending"
run gone stop;                  check "same-dir arm still found by directory" "$(has hc-X.stopped)" y
# Codex's daemon names a terminal that has since finished: not trusted, found by directory.
rm -f "$W"/.state/*; printf 'load\n%s\n120\n\n%s\n' "$W/n.md" "$W/proj/a" >"$W/.state/hc-X.pending"
run old stop;                   check "finished terminal's ID is not trusted" "$(has hc-X.stopped)" y
(( fail )) || echo PASS
exit $fail
