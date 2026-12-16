#!/usr/bin/env bash
# Claude Code hook (Stop + Notification): desktop notification with the session
# name (/rename title, else auto title, else cwd) and a one-line summary.
# One notification per Claude session, updated in place (replaces_id): title = latest
# status, body = event history "HH:MM <mark> text", newest first, last 8 lines.
# State: $NDIR/<session_id>.id (notification id), .hist (history).
# "notify.sh close" (UserPromptSubmit) closes it and clears the history.
# A listener per session (.listen = pid) watches NotificationClosed: when the user
# dismisses the notification (reason 2) it clears .id and .hist, so the next event
# starts a fresh notification. Timeout into history (reason 1) keeps them.
# State also: .hold (pid of the notify-send -A process that keeps the notification clickable).
# Click on the notification body (default action, no button shown): the listener
# switches Konsole to the session's tab, raises the window (KWin script), closes the
# notification and clears .id/.hist.
set -uo pipefail

NDIR="${XDG_RUNTIME_DIR:-/tmp}/claude-notify"
LOG="$HOME/.claude/hooks/notify.log"

# Debug log, off by default: set CLAUDE_KONSOLE_STATUS_DEBUG=1 (e.g. in settings.json "env").
log() {
  [[ "${CLAUDE_KONSOLE_STATUS_DEBUG:-0}" == 1 ]] || return 0
  echo "$(date -Is) $*" >>"$LOG"
}
SELF=$(readlink -f "$0")
ICON="$(dirname "$SELF")/../icon.svg"   # repo root; resolved through the ~/.claude/hooks symlink

# Switch Konsole to this session's tab and bring its window to the front.
# Konsole env comes from the Claude process the listener was started from.
focus_tab() {
  local svc=${KONSOLE_DBUS_SERVICE:-} win=${KONSOLE_DBUS_WINDOW:-} ses=${KONSOLE_DBUS_SESSION:-}
  local kpid cap m js sid
  [[ -n "$svc" && -n "$win" && -n "$ses" ]] || return 0
  qdbus6 "$svc" "$win" org.kde.konsole.Window.setCurrentSession "${ses##*/}" >/dev/null 2>&1 || return 0
  kpid=$(busctl --user status "$svc" 2>/dev/null | sed -n 's/^PID=//p')
  [[ -n "$kpid" ]] || return 0
  cap=$(qdbus6 "$svc" "$ses" title 1 2>/dev/null)   # window caption starts with the current tab title
  m="ccfocus-$$-$RANDOM"
  js=$(mktemp --suffix=.js) || return 0
  cat >"$js" <<JS
var pid = $kpid, cap = $(jq -n --arg c "$cap" '$c');
var ws = workspace.windowList().filter(function (w) { return w.pid == pid && w.normalWindow; });
var hit = ws.filter(function (w) { return cap && w.caption.indexOf(cap) == 0; });
var w = hit.length ? hit[0] : ws[0];
if (w) { w.minimized = false; workspace.activeWindow = w; }
JS
  sid=$(qdbus6 org.kde.KWin /Scripting org.kde.kwin.Scripting.loadScript "$js" "$m" 2>/dev/null)
  [[ -n "$sid" ]] && qdbus6 org.kde.KWin "/Scripting/Script$sid" org.kde.kwin.Script.run >/dev/null 2>&1
  qdbus6 org.kde.KWin /Scripting org.kde.kwin.Scripting.unloadScript "$m" >/dev/null 2>&1
  rm -f "$js"
}

if [[ "${1:-}" == _listen ]]; then
  session=$2
  IDF="$NDIR/$session.id" HISTF="$NDIR/$session.hist" LISTENF="$NDIR/$session.listen" HOLDF="$NDIR/$session.hold"
  exec </dev/null
  state=0 kind='' cid=''
  # Signal bodies: NotificationClosed = uint32 id, uint32 reason; ActionInvoked = uint32 id, string key.
  while read -r a b; do
    case "$a" in
      signal)
        state=0 kind=
        case "$b" in
          *member=NotificationClosed*) kind=closed state=1 ;;
          *member=ActionInvoked*)      kind=action state=1 ;;
        esac
        ;;
      uint32 | string)
        if ((state == 1)) && [[ "$a" == uint32 ]]; then
          cid=$b state=2
        elif ((state == 2)); then
          state=0
          [[ -f "$IDF" ]] || break                    # closed by a new prompt / session end
          [[ "$cid" == "$(cat "$IDF" 2>/dev/null)" ]] || continue
          if [[ "$kind" == action ]]; then
            log "clicked id=$cid action=$b session=$session"
            rm -f "$IDF" "$HISTF" "$HOLDF"
            focus_tab
            qdbus6 org.freedesktop.Notifications /org/freedesktop/Notifications \
              org.freedesktop.Notifications.CloseNotification "$cid" >/dev/null 2>&1
            break
          fi
          log "closed id=$cid reason=$b session=$session"
          if [[ "$b" == 2 ]]; then
            rm -f "$IDF" "$HISTF" "$HOLDF"
            break
          fi
        fi
        ;;
    esac
  done < <(timeout 24h dbus-monitor --session \
    "type='signal',interface='org.freedesktop.Notifications',member='NotificationClosed'" \
    "type='signal',interface='org.freedesktop.Notifications',member='ActionInvoked'" 2>/dev/null)
  kill $! 2>/dev/null
  [[ "$(cat "$LISTENF" 2>/dev/null)" == "$$" ]] && rm -f "$LISTENF"
  exit 0
fi

input=$(cat)
event=$(jq -r '.hook_event_name // empty' <<<"$input")
session=$(jq -r '.session_id // empty' <<<"$input")
IDF="$NDIR/${session:-unknown}.id"
HISTF="$NDIR/${session:-unknown}.hist"
LISTENF="$NDIR/${session:-unknown}.listen"
HOLDF="$NDIR/${session:-unknown}.hold"

if [[ "${1:-}" == close ]]; then
  rm -f "$HISTF"
  lp=$(cat "$LISTENF" 2>/dev/null) && { rm -f "$LISTENF"; pkill -P "$lp" 2>/dev/null; kill "$lp" 2>/dev/null; }
  hp=$(cat "$HOLDF" 2>/dev/null) && { rm -f "$HOLDF"; kill "$hp" 2>/dev/null; }
  id=$(cat "$IDF" 2>/dev/null) || exit 0
  rm -f "$IDF"
  qdbus6 org.freedesktop.Notifications /org/freedesktop/Notifications \
    org.freedesktop.Notifications.CloseNotification "$id" >/dev/null 2>&1
  exit 0
fi

# send URGENCY TITLE LINE: prepend "HH:MM LINE" to the history and replace this
# session's notification with title + history; stores the notification id.
send() {
  local urgency=$1 title=$2 line=$3 old new body
  mkdir -p "$NDIR"
  line=$(sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' <<<"$line")
  { printf '%s %s\n' "$(date +%H:%M)" "$line"; cat "$HISTF" 2>/dev/null; } | head -8 >"$HISTF.new"
  mv "$HISTF.new" "$HISTF"
  body=$(cat "$HISTF")
  old=$(cat "$IDF" 2>/dev/null)
  # Plasma shows a notification with actions only while its sender stays on the bus:
  # a detached notify-send -A ("holder") keeps it clickable; "default" = click on the body.
  # A new holder replaces the notification in place, then the previous holder is stopped.
  local out="$NDIR/$session.out.$$" hp oh
  local icon=()
  [[ -r "$ICON" ]] && icon=(-i "$(readlink -f "$ICON")")
  setsid notify-send -p ${old:+-r "$old"} -u "$urgency" -a 'Claude Code' "${icon[@]}" \
    -A default='Go to tab' "$title" "$body" </dev/null >"$out" 2>/dev/null &
  hp=$!
  for _ in {1..30}; do
    new=$(head -1 "$out" 2>/dev/null)
    [[ "$new" =~ ^[0-9]+$ ]] && break
    sleep 0.1
  done
  rm -f "$out"
  oh=$(cat "$HOLDF" 2>/dev/null)
  echo "$hp" >"$HOLDF"
  [[ -n "$oh" && "$oh" != "$hp" ]] && kill "$oh" 2>/dev/null
  [[ "$new" =~ ^[0-9]+$ ]] && echo "$new" >"$IDF"
  local lp
  lp=$(cat "$LISTENF" 2>/dev/null)
  if [[ -z "$lp" ]] || ! kill -0 "$lp" 2>/dev/null; then
    setsid "$SELF" _listen "$session" </dev/null >/dev/null 2>&1 &
    echo $! >"$LISTENF"
  fi
}
transcript=$(jq -r '.transcript_path // empty' <<<"$input")
cwd=$(jq -r '.cwd // empty' <<<"$input")

name=
if [[ -r "$transcript" ]]; then
  name=$(jq -r 'select(.type == "custom-title") | .customTitle' "$transcript" 2>/dev/null | tail -1)
  [[ -n "$name" ]] || name=$(jq -r 'select(.type == "ai-title") | .aiTitle' "$transcript" 2>/dev/null | tail -1)
fi
[[ -n "$name" ]] || name=$(basename "${cwd:-$PWD}")

# First meaningful line of a message, markdown stripped, max 140 chars.
oneline() {
  sed -E 's/[*`#>|]//g; s/^[[:space:]-]+//; s/[[:space:]]+$//' | grep -m1 -v '^$' | cut -c1-140
}

# True when the user is looking at this session: screen unlocked, Konsole is the
# focused window (KWin script) and this session's tab is the window's current tab.
watching() {
  [[ -n "${KONSOLE_DBUS_SERVICE:-}" && -n "${KONSOLE_DBUS_SESSION:-}" && -n "${KONSOLE_DBUS_WINDOW:-}" ]] || return 1
  [[ "$(qdbus6 org.freedesktop.ScreenSaver /ScreenSaver org.freedesktop.ScreenSaver.GetActive 2>/dev/null)" == false ]] || return 1
  [[ "$(qdbus6 "$KONSOLE_DBUS_SERVICE" "$KONSOLE_DBUS_WINDOW" org.kde.konsole.Window.currentSession 2>/dev/null)" \
     == "${KONSOLE_DBUS_SESSION##*/}" ]] || return 1

  local kpid marker js id out
  kpid=$(busctl --user status "$KONSOLE_DBUS_SERVICE" 2>/dev/null | sed -n 's/^PID=//p')
  [[ -n "$kpid" ]] || return 1
  marker="ccfocus-$$-$RANDOM"
  js=$(mktemp --suffix=.js) || return 1
  printf 'var w = workspace.activeWindow; print("%s " + (w ? w.pid : 0));\n' "$marker" >"$js"
  id=$(qdbus6 org.kde.KWin /Scripting org.kde.kwin.Scripting.loadScript "$js" "$marker" 2>/dev/null)
  [[ -n "$id" ]] && qdbus6 org.kde.KWin "/Scripting/Script$id" org.kde.kwin.Script.run >/dev/null 2>&1
  qdbus6 org.kde.KWin /Scripting org.kde.kwin.Scripting.unloadScript "$marker" >/dev/null 2>&1
  rm -f "$js"
  for _ in 1 2 3 4 5; do
    out=$(journalctl --user --since "-30s" -o cat 2>/dev/null | grep -m1 "$marker" | awk '{print $NF}')
    [[ -n "$out" ]] && break
    sleep 0.1
  done
  [[ "$out" == "$kpid" ]]
}

if watching; then
  log "$event [$name] suppressed (watching)"
  exit 0
fi
log "$event [$name] notified"

case "$event" in
  Notification)
    body=$(jq -r '.message // "Needs input"' <<<"$input")
    case "$(jq -r '.notification_type // empty' <<<"$input")" in
      idle_prompt)       exit 0 ;;   # idle is shown in the tab only
      auth_success)      exit 0 ;;   # login succeeded: nothing to do
      permission_prompt) mark=❗ ;;
      *)                 mark=❓ ;;
    esac
    send critical "✳ $mark $name" "$mark $body"
    ;;
  Stop)
    msg=$(jq -r '.last_assistant_message // empty' <<<"$input")
    if [[ -z "$msg" && -r "$transcript" ]]; then
      msg=$(jq -rs '[.[] | select(.type == "assistant") | .message.content[]? | select(.type == "text") | .text] | last // empty' \
        "$transcript" 2>/dev/null)
    fi
    summary=$(printf '%s\n' "$msg" | oneline)
    send critical "✳ ✅ $name" "✅ ${summary:-Finished}"
    ;;
esac
exit 0
