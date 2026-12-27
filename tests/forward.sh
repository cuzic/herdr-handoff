#!/usr/bin/env bash
# A copy in a version-named cache directory hands over to the newest sibling copy.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd -P)/scripts/hc-handoff.sh"
BASH_UT="${BASH_UNDER_TEST:-/bin/bash}"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fail=0; check() { [[ $2 == "$3" ]] || { echo "FAIL $1: got '$2'"; fail=1; }; }
copy() { mkdir -p "$1/scripts"; cp "$SCRIPT" "$1/scripts/hc-handoff.sh"; }
stub() { mkdir -p "$1/scripts"; printf '#!%s\necho "%s $*"\n' "$BASH_UT" "$2" >"$1/scripts/hc-handoff.sh"; chmod +x "$1/scripts/hc-handoff.sh"; }
run() { HOME="$W" HERDR_HANDOFF_DIR="$W/h" "$BASH_UT" "$1/scripts/hc-handoff.sh" "${@:2}" 2>&1; }

c="$W/cache/herdr-handoff/herdr-handoff"
copy "$c/0.4.9"
stub "$c/0.4.10" newest
stub "$c/0.4.2" older
mkdir -p "$c/0.5.0"                      # no script inside: not a copy
check "forwards to the highest version" "$(run "$c/0.4.9" path)" "newest path"
check "the newest copy runs itself" "$(run "$c/0.4.10" path)" "newest path"
copy "$c/0.4.10"
case $(run "$c/0.4.9" path) in "$W/h/"*) ;; *) echo "FAIL newest real copy did not run itself"; fail=1 ;; esac
copy "$W/checkout"; stub "$W/9.9.9" other
case $(run "$W/checkout" path) in "$W/h/"*) ;; *) echo "FAIL a checkout forwarded"; fail=1 ;; esac
m="$W/muse/herdr-handoff"; copy "$m/044f03f4/package"
case $(run "$m/044f03f4/package" path) in "$W/h/"*) ;; *) echo "FAIL a hash-named cache forwarded"; fail=1 ;; esac
(( fail )) || echo PASS
exit $fail
