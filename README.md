# claude-konsole-status

Claude Code session status in KDE Konsole tab titles and Plasma notifications.

### Konsole tab titles

Each tab running Claude Code shows `✳ <status> <topic>`. From left to right:
◐ working (a half circle rotating once per second: ◐ ◓ ◑ ◒), ✅ finished,
❓ question, ❗ permission needed, 💤 idle (finished and already seen).

![Konsole tab bar: five Claude sessions showing working, finished, question, permission and idle status](docs/tabs.png)

### Desktop notifications

One notification per session, updated in place: the title shows the latest status,
the body lists the session's events, newest first. Clicking a notification switches
Konsole to that session's tab and closes it.

![Two Plasma notifications: release-notes with three history lines, deploy-api with one question](docs/notifications.png)

## Behaviour

| Event | Konsole tab title | Notification (critical, stays until closed) |
|---|---|---|
| Claude working | `✳ ◐◓◑◒ topic`, rotating once per second | — |
| Finished (`Stop`) | `✳ ✅ topic` | `✳ ✅ name`, line added |
| Permission prompt | `✳ ❗ topic` | `✳ ❗ name`, line added |
| Question (`AskUserQuestion`, other notification types) | `✳ ❓ topic` | `✳ ❓ name`, line added |
| Tab viewed (after ✅/❗/❓) | unchanged until left | closed, history cleared |
| Tab viewed, then left | `✳ 💤 topic` | — |
| Session start | `✳ 💤 topic` | — |
| Idle 60 s (`idle_prompt`) | no change | — |
| Click on the notification | Konsole switches to the session's tab and is raised | closed, history cleared |
| Notification dismissed (X) | — | history cleared; next event starts fresh |
| New prompt / session end | spinner / shell title | closed |

- Topic: `/rename` title, else Claude's auto title, else the cwd name.
- Notification: one per session, updated in place. The body lists events newest first, last 8 lines.
- A notification is suppressed while the user is looking at the session's tab: screen unlocked, Konsole focused, tab current.

## Install

```
./install.sh
```

- Symlinks `hooks/*.sh` into `~/.claude/hooks/`. An existing different file is kept as `<file>.pre-install-<ts>`.
- Merges `hooks.json` into `~/.claude/settings.json`. This is idempotent: entries are matched by the command after `.claude/hooks/`, and other hooks are untouched. A backup is written only on change.
- Sets the Konsole default profile's tab title format to `%w`. Open tabs keep their old format until Konsole restarts.

`./uninstall.sh` removes the hook entries and symlinks, stops background processes and removes the runtime state. It leaves the Konsole profile as it is.

## Dependencies

KDE Plasma 6 (KWin scripting, notification server), Konsole, `qdbus6`, `jq`, `notify-send` ≥ 0.8 (`-p`, `-r`, `-A`), `dbus-monitor`, `busctl`, `kreadconfig6`/`kwriteconfig6`, `journalctl`.

Tested on: KDE Plasma 6.6.7 (Wayland), Konsole 25.12.3, Claude Code 2.1.348.

## How it works

`hooks/tab-status.sh` (tab title):
- Sets the session's tab title over Konsole D-Bus: `setTabTitleFormat`, plus `setTitle` so the change shows at once. Konsole otherwise applies a new format only on its ~2 s refresh.
- One background worker per tab (`$XDG_RUNTIME_DIR/claude-tab-status/<tab>.pid` = `pid:mode`):
  - `spin` rotates the frame.
  - `watch` holds ✅/❗/❓ until the tab has been viewed and left, then sets 💤. The first view also runs `notify.sh close` for the session.
- Claude's own terminal title (`%w`) is not used: its prefix varies (`✳`, `◐`/`◑`, empty).

`hooks/notify.sh` (notifications), state in `$XDG_RUNTIME_DIR/claude-notify/<session_id>.*`:
- `.id`: the notification ID.
- `.hist`: the body history.
- `.hold`: a detached `notify-send -A default` process. Plasma shows a notification with actions only while its sender is connected. Each update replaces the notification in place (`-r`), then the previous holder is stopped.
- `.listen`: a `dbus-monitor` listener.
  - `ActionInvoked`: Konsole `setCurrentSession`, KWin script to activate the window, close the notification.
  - `NotificationClosed` reason 2 (dismissed): clear the history.
  - Reason 1 (expired into history): keep it.

## License

[MIT](LICENSE)
