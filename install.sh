#!/usr/bin/env bash
# Install: symlink hooks/*.sh into ~/.claude/hooks, merge hooks.json into
# ~/.claude/settings.json (idempotent: an entry whose command already exists is
# skipped), set the Konsole default profile's tab title format to %w.
set -euo pipefail

REPO=$(cd "$(dirname "$0")" && pwd)
HOOKDIR="$HOME/.claude/hooks"
SETTINGS="$HOME/.claude/settings.json"
TS=$(date +%Y%m%d-%H%M%S)

for dep in jq qdbus6 notify-send dbus-monitor busctl kwriteconfig6 kreadconfig6; do
  command -v "$dep" >/dev/null || { echo "missing dependency: $dep" >&2; exit 1; }
done

# 1. Symlinks. A differing existing file is kept as <file>.pre-install-<ts>.
mkdir -p "$HOOKDIR"
for src in "$REPO"/hooks/*.sh; do
  dst="$HOOKDIR/$(basename "$src")"
  if [[ -L "$dst" && "$(readlink -f "$dst")" == "$src" ]]; then
    echo "link ok:   $dst"
    continue
  fi
  if [[ -e "$dst" && ! -L "$dst" ]] && ! cmp -s "$src" "$dst"; then
    mv "$dst" "$dst.pre-install-$TS"
    echo "kept old:  $dst.pre-install-$TS"
  fi
  ln -sfn "$src" "$dst"
  echo "linked:    $dst -> $src"
done

# 2. Hook entries in settings.json.
[[ -f "$SETTINGS" ]] || echo '{}' >"$SETTINGS"
new=$(jq --slurpfile want "$REPO/hooks.json" '
  def norm: sub("^.*\\.claude/hooks/"; "");
  reduce $want[0][] as $h (.;
    if any(.hooks[$h.event][]?.hooks[]?; (.command | norm) == ($h.command | norm)) then .
    else .hooks[$h.event] += [
      ({hooks: [{type: "command", command: $h.command, timeout: $h.timeout}]}
       + (if $h.matcher then {matcher: $h.matcher} else {} end))
    ]
    end)' "$SETTINGS")
if [[ "$new" == "$(jq . "$SETTINGS")" ]]; then
  echo "settings:  all hook entries present, unchanged"
else
  cp -p "$SETTINGS" "$SETTINGS.bak-install-$TS"
  printf '%s\n' "$new" >"$SETTINGS"
  echo "settings:  hook entries added (backup $SETTINGS.bak-install-$TS)"
fi

# 3. Konsole: tab title = title set by the program (%w), so the hooks can drive it.
profile=$(kreadconfig6 --file konsolerc --group 'Desktop Entry' --key DefaultProfile)
if [[ -n "$profile" ]]; then
  pfile="$HOME/.local/share/konsole/$profile"
  kwriteconfig6 --file "$pfile" --group General --key LocalTabTitleFormat '%w'
  kwriteconfig6 --file "$pfile" --group General --key RemoteTabTitleFormat '%w'
  echo "konsole:   $profile tab title format = %w (new tabs; open tabs keep theirs until restart)"
else
  echo "konsole:   no DefaultProfile in konsolerc; set Tabs > Tab title format to %w by hand" >&2
fi
