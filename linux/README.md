# Headroom for Linux

Headroom samples memory and disk pressure every 15 seconds and logs confirmed
transitions. It can deliver desktop alerts and optionally read plan quotas
from a local JSON file.

## Requirements

- Linux with `/proc` mounted and Python 3.11 or newer.
- A systemd user manager for the recommended installation. The standalone
  `headroomctl` fallback uses Bash and the Linux `flock` and `setsid` utilities.
- Optional desktop delivery uses `dbus-next` installed for the Python
  interpreter and a session notification daemon. The fallback uses
  `xmessage` on X11. Sampling and logs work headless.

## Install with systemd

From the repository root:

```sh
install -Dm755 linux/headroom_linux.py ~/.local/bin/headroom-linux
install -Dm644 linux/headroom.service ~/.config/systemd/user/headroom.service
systemctl --user daemon-reload
systemctl --user enable --now headroom.service
```

If your systemd user manager uses a custom `XDG_CONFIG_HOME`, install the unit
under its `systemd/user` directory. For desktop notifications, the monitor
uses the service environment's `DBUS_SESSION_BUS_ADDRESS` (or the user bus at
`$XDG_RUNTIME_DIR/bus`) and `DISPLAY`. If your X11 session does not populate
the user manager's display environment, run the following from a terminal
inside that session. Include `XAUTHORITY` if your session sets it.

```sh
systemctl --user import-environment DISPLAY
systemctl --user restart headroom.service
```

## Configuration

Copy `linux/headroom.example.toml` to
`${XDG_CONFIG_HOME:-$HOME/.config}/headroom/config.toml` to override defaults.
Restart the service after changing config. The CLI also accepts
`--config PATH` before the command.

- **Memory** uses `MemAvailable` and PSI when available. Critical starts below
  5% available or at 1% PSI full avg10. Elevated starts below 10% available or
  at 5% PSI some avg10.
- **Disk** checks the home filesystem by default. Set
  `[disk]` `paths = ["~", "/mnt/data"]` to check more filesystems. Paths on
  the same device share a check. The legacy `path` accepts one path if
  `paths` is absent. Low starts below 10% free and Critical below 5%.
- **Processes** are ranked by resident memory (`VmRSS`) among readable
  processes owned by the current user. RSS includes shared pages.
- **Quota** is off by default. Set `[quota]` `enabled = true` and optionally
  set `usage_json`. With an empty path, Headroom reads
  `${XDG_DATA_HOME:-$HOME/.local/share}/headroom/usage.json`. Supply the file
  from your own exporter. It has the form
  `{"plans": [{"id": "example", "left": "15%", "reset_at": "2030-01-01T00:00:00Z"}]}`.
  Use an ISO 8601 timestamp with a timezone when the reset is known. Headroom
  ignores readings past their reset. Warn starts at 20% left and Critical
  at 10%. A known reset rearms alerts for the next window.

Two consecutive samples confirm worsening and three beyond the configured
clear thresholds confirm recovery. Confirmed worsening and full recovery
are eligible for desktop delivery, with a per-key cooldown of 15 minutes
by default.

Run `~/.local/bin/headroom-linux once` for a fresh read-only sample,
`status` for the last daemon snapshot, `top` for the current process
ranking, or `test-notify` for a desktop delivery attempt. The default state
directory is `${XDG_STATE_HOME:-$HOME/.local/state}/headroom/`.

| File | Contents |
| --- | --- |
| `state.json` | Confirmed states, sample streaks, quota resets and alert cooldowns |
| `status.json` | Latest resource measurements, top processes and alert |
| `alerts.log` | Alert decisions and delivery outcomes |
| `monitor.log` | Transition and diagnostic log with 1 MiB rotation and three backups |
| `headroom.pid`, `supervisor.log` | Supervisor PID and diagnostics for the standalone fallback |

## Standalone fallback

From the checkout, run `linux/headroomctl start`. The controller also supports
`status`, `logs`, `restart` and `stop`. It uses `/usr/bin/python3` by default.
Set `HEADROOM_PYTHON` to an absolute interpreter path if needed. For login
startup, run `linux/headroomctl install-autostart` from a desktop that supports
XDG Autostart and keep the checkout at the same location. Use one startup
method per user.

## Uninstall

```sh
systemctl --user disable --now headroom.service
rm ~/.config/systemd/user/headroom.service ~/.local/bin/headroom-linux
systemctl --user daemon-reload
```

Adjust the unit path if you installed it in a custom config directory. For the
standalone fallback, run `linux/headroomctl stop` and
`linux/headroomctl uninstall-autostart` from the checkout. To discard settings
and history, remove the Headroom config and state directories listed above,
along with any custom state or log files you configured.

## Tests

From the repository root, run `python3 -m unittest linux.test_headroom_linux`.
Notification delivery is mocked.
