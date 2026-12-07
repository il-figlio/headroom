# Headroom for Linux

This Python 3.13 rewrite reads Linux kernel metrics directly. It uses the standard
library and can use the optional `dbus-next` package for desktop notifications.

- **Memory** maps macOS Normal, Elevated, and Critical to Linux `MemAvailable`
  and memory pressure stall information (PSI). Critical starts below 5% available
  memory or at 1% PSI full avg10. Elevated starts below 10% available memory or
  at 5% PSI some avg10. Systems without PSI use available memory alone.
- **Disk** uses the 10% and 5% free-space thresholds from
  [Disk.swift](../Sources/HeadroomCore/Disk.swift), measured on the filesystem
  containing each configured path. Paths on the same device share one check,
  with independent hysteresis and alert cooldowns for each device.
- **Processes** are ranked by resident memory (`VmRSS`) whenever their
  `/proc/<pid>/status` is readable. RSS includes shared pages.
- **Quota** checks each plan ID with a percentage in `left`. Warn starts at
  20% left and Critical at 10%. A reset timestamp rearms that plan once.

The default sampling interval is 15 seconds. Worsening takes two consecutive
samples and recovery takes three samples past the configured clear thresholds.
Confirmed worsening and full recovery are eligible for desktop delivery.
The per-key cooldown defaults to 15 minutes, applies to recovery, and records
suppressed deliveries in the alert log.

## Commands

From the repository root:

```sh
python3 linux/headroom_linux.py once
python3 linux/headroom_linux.py top
python3 linux/headroom_linux.py status
python3 linux/headroom_linux.py test-notify
linux/headroomctl start
linux/headroomctl status
linux/headroomctl logs
linux/headroomctl restart
linux/headroomctl stop
```

`once` prints a fresh sample without writing state or sending alerts. `status`
prints the last daemon snapshot. Both work headless. `test-notify` attempts a
real desktop notification. The monitor resolves the display at delivery time,
prefers its D-Bus notification service, and falls back to short-lived X11 popups.

`headroomctl` uses a detached supervisor with restart backoff. Run
`linux/headroomctl install-autostart` to start it on XFCE login and
`linux/headroomctl uninstall-autostart` to remove that login entry. Keep the
checkout at the path used for installation. The supervisor uses
`/usr/bin/python3` by default. Set `HEADROOM_PYTHON` to use another Python 3.13
interpreter.

On hosts with a working systemd user manager, the optional
`headroom.service` is another way to run the monitor. Copy the script to
`~/.local/lib/headroom/headroom_linux.py` and the service to
`~/.config/systemd/user/headroom.service`. Run `systemctl --user daemon-reload`
and `systemctl --user enable --now headroom.service`. Use one startup method.

## Configuration and files

Copy `headroom.example.toml` to `~/.config/headroom/config.toml` to override
defaults, or pass `--config PATH` to the Python CLI. The default state directory
is `~/.local/state/headroom/`.

Set `[disk]` `paths = ["~", "/workspace"]` to sample the filesystems
containing the home directory and workspace. The legacy `path` setting
accepts a single path when `paths` is absent. The `disk` object in
`status.json` and `once` output maps device keys to measurements and their
mount paths. Disk alerts include the mount path.

| File | Contents |
| --- | --- |
| `state.json` | Confirmed states, sample streaks, quota resets, and alert cooldowns |
| `status.json` | Atomic snapshot of resources, top processes, confirmed states, and the last alert |
| `alerts.log` | One line per alert with its delivery outcome |
| `monitor.log` | Transition and diagnostic log with 1 MiB rotation and three backups |
| `headroom.pid`, `supervisor.log` | Supervisor PID and startup diagnostics |

Run `python3 -m unittest linux.test_headroom_linux` from the repository root.
Notification delivery is mocked.
