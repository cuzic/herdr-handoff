#!/usr/bin/env bash
# An armed terminal is found by the terminal, even if `start` ran in another directory;
# an arm nothing matches is logged. No hc: HC_TERMINAL_ID is trusted as is.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd -P)/scripts/hc-handoff.sh"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/.state" "$W/a" "$W/b"; echo '# x' >"$W/n.md"
run() { echo "{\"cwd\":\"$W/a\"}" | env -i PATH="$(dirname "$(command -v jq)"):/usr/bin:/bin" HOME="$W" HERDR_HANDOFF_DIR="$W" HC_TERMINAL_ID="$1" bash "$SCRIPT" "${@:2}" >/dev/null; }
arm() { printf 'load\n%s\n120\n\n%s\n' "$W/n.md" "$W/b" >"$W/.state/hc-t8w.pending"; }
fail=0; check() { [[ $2 == "$3" ]] || { echo "FAIL $1: got '$2'"; fail=1; }; }
arm; run t8w stop;  check "stop with other cwd" "$([[ -f $W/.state/hc-t8w.stopped ]] && echo y)" y
arm; run t8w session-start; check "load with other cwd" "$([[ -f $W/.state/hc-t8w.loaded ]] && echo y)" y
rm -f "$W"/.state/*; arm; : >"$W/.hc-handoff.log"; run other stop
check "other terminal untouched" "$([[ -f $W/.state/hc-t8w.stopped ]] && echo y)" ""
check "ignored arm logged" "$(grep -c 'armed slot(s) hc-t8w .*ignored: cwd=' "$W/.hc-handoff.log")" 1
exit $fail
