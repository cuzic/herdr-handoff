#!/usr/bin/env bash
# Update herdr-handoff in every agent that has it installed.
#
#   scripts/update-all.sh          from a checkout (or any copy of the plugin)
#
# Claude Code and Codex: their running sessions switch to the new copy at their next hook or
# skill call (hc-handoff.sh hands over to the newest installed copy). Muse Code: the update
# turns its hooks off until you approve them; this script never approves on your behalf.
set -uo pipefail
name=herdr-handoff
rc=0
# timeout(1) is not on stock macOS; run unbounded there.
bounded() { if command -v timeout >/dev/null; then timeout "$@"; else shift; "$@"; fi; }
step() {
  echo "+ $*"
  bounded "${HERDR_HANDOFF_UPDATE_TIMEOUT:-300}" "$@" || { echo "  failed: $*" >&2; rc=1; }
}

if command -v claude >/dev/null && bounded 60 claude plugin list 2>/dev/null | grep -q "$name@$name"; then
  step claude plugin marketplace update "$name"
  step claude plugin update "$name@$name"
else
  echo "Claude Code: $name is not installed; skipped"
fi

# `codex plugin list` also queries remote marketplaces, so look in the config instead.
if command -v codex >/dev/null && grep -qF "[plugins.\"$name@$name\"]" "${CODEX_HOME:-$HOME/.codex}/config.toml" 2>/dev/null; then
  # Only Git marketplaces have a snapshot to refresh; a local one is read as it is.
  if ! grep -A3 -F "[marketplaces.$name]" "${CODEX_HOME:-$HOME/.codex}/config.toml" | grep -q 'source_type = "local"'; then
    step codex plugin marketplace upgrade "$name"
  fi
  step codex plugin add "$name@$name"
  echo "Codex: if the hooks changed, trust them at the next start (\"Hooks need review\")."
else
  echo "Codex: $name is not installed; skipped"
fi

if command -v muse >/dev/null && bounded 60 muse plugins list 2>/dev/null | grep -q "$name"; then
  step muse plugins update "$name"
  echo "Muse Code: review and approve the updated hooks yourself: muse plugins approve $name"
  echo "  (running Muse Code sessions keep their copy; start a new session to use the update)"
else
  echo "Muse Code: $name is not installed; skipped"
fi
exit $rc
