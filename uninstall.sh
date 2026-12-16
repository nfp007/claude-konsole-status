#!/usr/bin/env bash
# Uninstall: remove the hooks.json entries from ~/.claude/settings.json, remove the
# symlinks into this repo, stop workers/listeners. Konsole profile is left as is.
set -euo pipefail

REPO=$(cd "$(dirname "$0")" && pwd)
HOOKDIR="$HOME/.claude/hooks"
SETTINGS="$HOME/.claude/settings.json"
TS=$(date +%Y%m%d-%H%M%S)

if [[ -f "$SETTINGS" ]]; then
  cp -p "$SETTINGS" "$SETTINGS.bak-uninstall-$TS"
  jq --slurpfile want "$REPO/hooks.json" '
    def norm: sub("^.*\\.claude/hooks/"; "");
    [$want[0][].command | norm] as $cmds
    | .hooks |= (
        with_entries(.value |= (
          map(.hooks |= map(select((.command | norm) as $c | any($cmds[]; . == $c) | not)))
          | map(select(.hooks | length > 0))))
        | with_entries(select(.value | length > 0)))' \
    "$SETTINGS.bak-uninstall-$TS" >"$SETTINGS"
  echo "settings:  hook entries removed (backup $SETTINGS.bak-uninstall-$TS)"
fi

for src in "$REPO"/hooks/*.sh; do
  dst="$HOOKDIR/$(basename "$src")"
  if [[ -L "$dst" && "$(readlink -f "$dst")" == "$src" ]]; then
    rm "$dst"
    echo "unlinked:  $dst"
  fi
done

pkill -f 'tab-status.sh _worker' 2>/dev/null || true
pkill -f 'notify.sh _listen' 2>/dev/null || true
rm -rf "${XDG_RUNTIME_DIR:-/tmp}/claude-tab-status" "${XDG_RUNTIME_DIR:-/tmp}/claude-notify"
echo "stopped:   workers and listeners, runtime state removed"
