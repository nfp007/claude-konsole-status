#!/usr/bin/env bash
# Claude Code hook: status in the Konsole tab title.
# Usage: tab-status.sh working|attention|done|idle|end|notify  (hook JSON on stdin)
# Title is always "✳ <status> <topic>" (fixed layout, Claude icon first):
#   working   -> worker rotates status ◐◓◑◒ once per second
#   (first look at the tab in watch mode also closes the session's notification: notify.sh close)
#   attention -> ❗ (permission), question -> ❓, done -> ✅; held until the user has looked at the tab and
#                left it again, then 💤 (worker watches focus once per second)
#   idle      -> 💤 (session start)
#   end       -> "%w" (back to the shell's own title)
# Claude's own title (%w) is not used: its prefix varies (✳, ◐/◑, empty).
# One background worker per tab; its pid file holds "<pid>:<mode>".
set -uo pipefail

[[ -n "${KONSOLE_DBUS_SERVICE:-}" && -n "${KONSOLE_DBUS_SESSION:-}" ]] || exit 0

RUN="${XDG_RUNTIME_DIR:-/tmp}/claude-tab-status"
PIDF="$RUN/${KONSOLE_DBUS_SESSION##*/}.pid"
SELF=$(readlink -f "$0")
SVC=$KONSOLE_DBUS_SERVICE

# Konsole re-evaluates a changed format only on its ~2 s refresh; a literal title
# (no %-codes) is also pushed as the displayed title so it shows at once.
set_fmt() {
  local ctx
  for ctx in 0 1; do
    qdbus6 "$SVC" "$KONSOLE_DBUS_SESSION" setTabTitleFormat "$ctx" "$1" >/dev/null 2>&1
  done
  [[ "$1" == *%* ]] || qdbus6 "$SVC" "$KONSOLE_DBUS_SESSION" setTitle 1 "$1" >/dev/null 2>&1
}

# /rename title, else Claude's auto title, else cwd name. '%' would be a Konsole format code.
topic() {
  local transcript=$1 cwd=$2 lines t=
  if [[ -r "$transcript" ]]; then
    lines=$(grep -E '"type":"(custom-title|ai-title)"' "$transcript" 2>/dev/null)
    t=$(jq -r 'select(.type == "custom-title") | .customTitle // empty' <<<"$lines" 2>/dev/null | tail -1)
    [[ -n "$t" ]] || t=$(jq -r 'select(.type == "ai-title") | .aiTitle // empty' <<<"$lines" 2>/dev/null | tail -1)
  fi
  [[ -n "$t" ]] || t=$(basename "${cwd:-$PWD}")
  printf '%s' "${t//%/％}"
}

# User is looking at this tab: screen unlocked, Konsole window focused, tab current.
viewing() {
  local win=${KONSOLE_DBUS_WINDOW:-}
  [[ -n "$win" ]] || return 1
  [[ "$(qdbus6 org.freedesktop.ScreenSaver /ScreenSaver org.freedesktop.ScreenSaver.GetActive 2>/dev/null)" == false ]] || return 1
  [[ "$(qdbus6 "$SVC" "/konsole/MainWindow_${win##*/}" org.qtproject.Qt.QWidget.isActiveWindow 2>/dev/null)" == true ]] || return 1
  [[ "$(qdbus6 "$SVC" "$win" org.kde.konsole.Window.currentSession 2>/dev/null)" == "${KONSOLE_DBUS_SESSION##*/}" ]]
}

# Background worker: runs while its Claude process lives and the pid file names it.
if [[ "${1:-}" == _worker ]]; then
  mode=$2 claude_pid=$3 transcript=$4 cwd=$5 session=${6:-}
  me="$$:$mode"
  alive() { kill -0 "$claude_pid" 2>/dev/null && [[ "$(cat "$PIDF" 2>/dev/null)" == "$me" ]]; }
  frames=(◐ ◓ ◑ ◒)
  i=0 seen=0
  while alive; do
    case "$mode" in
      spin)
        set_fmt "✳ ${frames[i % 4]} $(topic "$transcript" "$cwd")"
        i=$((i + 1))
        ;;
      watch)
        if viewing; then
          # First look at the tab: the session's desktop notification is no longer needed.
          if ((!seen)) && [[ -n "$session" ]]; then
            jq -n --arg s "$session" '{session_id: $s}' | "$(dirname "$SELF")/notify.sh" close >/dev/null 2>&1
          fi
          seen=1
        elif ((seen)); then
          alive && set_fmt "✳ 💤 $(topic "$transcript" "$cwd")"
          [[ "$(cat "$PIDF" 2>/dev/null)" == "$me" ]] && rm -f "$PIDF"
          exit 0
        fi
        ;;
    esac
    sleep 1
  done
  exit 0
fi

worker_mode() { local c; c=$(cat "$PIDF" 2>/dev/null) || return 1; kill -0 "${c%%:*}" 2>/dev/null && echo "${c#*:}"; }

stop_worker() {
  local c
  c=$(cat "$PIDF" 2>/dev/null) || return 0
  rm -f "$PIDF"
  [[ -n "${c%%:*}" ]] && kill "${c%%:*}" 2>/dev/null
}

# Nearest ancestor process named "claude" (the session this hook belongs to).
claude_pid() {
  local p=$PPID
  while [[ "$p" -gt 1 ]]; do
    [[ "$(cat /proc/"$p"/comm 2>/dev/null)" == claude ]] && { echo "$p"; return; }
    p=$(awk '{print $4}' /proc/"$p"/stat 2>/dev/null) || return
  done
}

start_worker() {
  local cpid
  cpid=$(claude_pid)
  [[ -n "$cpid" ]] || return 0
  mkdir -p "$RUN"
  # Pid file is written by the worker's parent shell (same pid after exec) before its first check.
  # shellcheck disable=SC2016  # $$ and $1.. are expanded by the inner bash -c, not here
  setsid bash -c 'echo "$$:$2" >"$1"; exec "$3" _worker "$2" "$4" "$5" "$6" "$7"' _ \
    "$PIDF" "$1" "$SELF" "$cpid" "$transcript" "$cwd" "$session" </dev/null >/dev/null 2>&1 &
}

state=${1:-}
input=$(cat)
transcript=$(jq -r '.transcript_path // empty' <<<"$input" 2>/dev/null)
cwd=$(jq -r '.cwd // empty' <<<"$input" 2>/dev/null)
session=$(jq -r '.session_id // empty' <<<"$input" 2>/dev/null)

if [[ "$state" == notify ]]; then
  case "$(jq -r '.notification_type // empty' <<<"$input" 2>/dev/null)" in
    idle_prompt | auth_success) exit 0 ;;   # 💤 comes from the focus watch, not the timer
    permission_prompt)          state=attention ;;
    *)                          state=question ;;
  esac
fi

case "$state" in
  working)
    [[ "$(worker_mode)" == spin ]] && exit 0   # already spinning
    stop_worker
    start_worker spin
    ;;
  attention | question | done)
    stop_worker
    case "$state" in attention) m=❗ ;; question) m=❓ ;; done) m=✅ ;; esac
    set_fmt "✳ $m $(topic "$transcript" "$cwd")"
    start_worker watch
    ;;
  idle) stop_worker; set_fmt "✳ 💤 $(topic "$transcript" "$cwd")" ;;
  end)  stop_worker; set_fmt '%w' ;;
esac
exit 0
