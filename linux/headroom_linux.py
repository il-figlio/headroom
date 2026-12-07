#!/usr/bin/env python3
"""Sample Linux memory, disk and quota pressure."""
import argparse
import asyncio
import fcntl
import json
import logging
import os
import re
import socket
import stat
import subprocess
import tempfile
import time
import tomllib
from copy import deepcopy
from dataclasses import dataclass
from datetime import datetime
from logging.handlers import RotatingFileHandler
from pathlib import Path

STATE_DIR = Path("~/.local/state/headroom")
CONFIG_PATH = Path("~/.config/headroom/config.toml")
DEFAULTS = {
    "interval_seconds": 15,
    "top_n": 5,
    "memory": {"elevated_pct": 10, "critical_pct": 5,
               "psi_some_avg10": 5, "psi_full_avg10": 1},
    "disk": {"low_pct": 10, "critical_pct": 5, "paths": ["~", "/workspace"]},
    "hysteresis": {"clear_critical_pct": 7, "clear_low_pct": 12,
                   "enter_samples": 2, "exit_samples": 3,
                   "psi_full_clear": 0.5, "psi_some_clear": 2},
    "quota": {"enabled": True, "usage_json": "/workspace/ai-usage/usage.json",
              "warn_left_pct": 20, "critical_left_pct": 10, "clear_margin": 2},
    "notification": {"desktop": True, "recovery": True, "xmessage_timeout": 10,
                     "max_popups": 3, "rate_limit_minutes": 15},
    "paths": {"state": str(STATE_DIR / "state.json"),
              "status": str(STATE_DIR / "status.json"),
              "alerts": str(STATE_DIR / "alerts.log"),
              "monitor": str(STATE_DIR / "monitor.log")},
}
LABELS = {"memory": ("Normal", "Elevated", "Critical"),
          "disk": ("Ample", "Low", "Critical"),
          "quota": ("Ok", "Warn", "Critical")}
LOG = logging.getLogger("headroom")


def load_config(path):
    def merge(defaults, overrides):
        for key, value in overrides.items():
            if key not in defaults:
                raise ValueError(f"unknown config key {key}")
            default = defaults[key]
            if isinstance(default, dict) and isinstance(value, dict):
                merge(default, value)
                continue
            valid = type(value) is type(default)
            if type(default) in (int, float):
                valid = (type(value) in (int, float) and 0 <= value < float("inf")
                         and (key not in integer_keys or type(value) is int))
            if not valid or (key in positive_keys and value == 0):
                raise ValueError(f"invalid value for {key}")
            defaults[key] = value

    integer_keys = {"top_n", "enter_samples", "exit_samples", "max_popups",
                    "xmessage_timeout"}
    positive_keys = (integer_keys - {"top_n"}) | {"interval_seconds"}
    config = deepcopy(DEFAULTS)
    try:
        with path.expanduser().open("rb") as source:
            overrides = tomllib.load(source)
        disk = overrides.get("disk")
        if isinstance(disk, dict) and "path" in disk:
            legacy_path = disk.pop("path")
            if not isinstance(legacy_path, str) or not legacy_path.strip():
                raise ValueError("invalid value for disk.path")
            disk.setdefault("paths", [legacy_path])
        merge(config, overrides)
    except FileNotFoundError:
        pass
    paths = config["disk"]["paths"]
    if not paths or any(not isinstance(path, str) or not path.strip() or "\0" in path
                        for path in paths):
        raise ValueError("disk.paths must contain one or more non-empty paths")
    return config


def fields(text):
    return dict(line.split(":", 1) for line in text.splitlines() if ":" in line)


def parse_memory(text):
    values = fields(text)
    total = int(values["MemTotal"].split()[0])
    available = int(values["MemAvailable"].split()[0])
    return {"total_kib": total, "available_kib": available,
            "available_pct": 100 * available / total}


def parse_psi(text):
    result = {"some_avg10": None, "full_avg10": None}
    for line in text.splitlines():
        if not line.strip():
            continue
        kind, *metrics = line.split()
        key = f"{kind}_avg10"
        for metric in metrics:
            if key in result and metric.startswith("avg10="):
                result[key] = float(metric.split("=", 1)[1])
    return result


def parse_process(pid, text):
    values = fields(text)
    if "VmRSS" not in values:
        return None
    return {"pid": pid, "name": values["Name"].strip(),
            "uid": int(values["Uid"].split()[0]),
            "rss_kib": int(values["VmRSS"].split()[0])}


def top_processes(count, proc=Path("/proc")):
    if not count:
        return []
    processes = []
    for entry in proc.iterdir():
        if entry.name.isascii() and entry.name.isdecimal():
            try:
                process = parse_process(int(entry.name), (entry / "status").read_text(
                    encoding="utf-8", errors="replace"))
            except (OSError, ValueError, KeyError, IndexError):
                continue
            if process:
                processes.append(process)
    return sorted(processes, key=lambda p: (-p["rss_kib"], p["pid"]))[:count]


def parse_usage(data):
    if not isinstance(data, dict) or not isinstance(data.get("plans"), list):
        raise ValueError("expected a plans array")
    plans = {}
    for row in data["plans"]:
        if not isinstance(row, dict):
            continue
        plan_id, left = row.get("id"), row.get("left")
        if (not isinstance(plan_id, str) or not plan_id.strip()
                or not isinstance(left, str)
                or not re.fullmatch(r"[0-9]+(?:\.[0-9]+)?%", left.strip())):
            continue
        percent = float(left.strip()[:-1])
        if percent > 100:
            continue
        reset = row.get("reset_at")
        try:
            reset = datetime.fromisoformat(reset).timestamp() if isinstance(reset, str) else None
        except (ValueError, OverflowError, OSError):
            reset = None
        plans[plan_id] = {"left_pct": percent, "reset_at": reset}
    return plans


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     delete=False) as handle:
        temporary = Path(handle.name)
        try:
            json.dump(value, handle, indent=2, allow_nan=False)
            handle.write("\n")
            handle.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


@dataclass
class State:
    level: int = 0
    pending: int = 0
    samples: int = 0
    notified_at: float | None = None
    consumed_reset: float | None = None

    def advance(self, raw, retained, enter_samples, exit_samples):
        """Return the former level only when a transition is confirmed."""
        target = raw if raw > self.level else max(raw, min(self.level, retained))
        if target == self.level:
            self.samples = 0
            return None
        rising = target > self.level
        if self.samples and rising == (self.pending > self.level):
            self.samples += 1
            self.pending = min(self.pending, target) if rising else max(self.pending, target)
        else:
            self.pending, self.samples = target, 1
        if self.samples < (enter_samples if rising else exit_samples):
            return None
        former = self.level
        self.level, self.samples = self.pending, 0
        return former

    def rearm(self, reset, now):
        if reset is not None and reset <= now and (
                self.consumed_reset is None or reset > self.consumed_reset):
            self.level = self.samples = 0
            self.consumed_reset = reset


def severity(critical, warning):
    return 2 if critical else int(warning)


def memory_levels(memory, config):
    pct = memory["available_pct"]
    some = memory["some_avg10"] or 0
    full = memory["full_avg10"] or 0
    limits, clear = config["memory"], config["hysteresis"]
    return (
        severity(pct < limits["critical_pct"] or full >= limits["psi_full_avg10"],
                 pct < limits["elevated_pct"] or some >= limits["psi_some_avg10"]),
        severity(pct < clear["clear_critical_pct"] or full >= clear["psi_full_clear"],
                 pct < clear["clear_low_pct"] or some >= clear["psi_some_clear"]),
    )


def disk_samples(paths, proc):
    try:
        mountinfo = (proc / "self/mountinfo").read_text(errors="surrogateescape")
    except OSError:
        mountinfo = ""
    mounts = []
    for line in mountinfo.splitlines():
        mount = line.split()[4]  # Mount point in the Linux mountinfo format.
        mounts.append(Path(re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), mount)))
    mounts.sort(key=lambda mount: len(mount.parts), reverse=True)

    disks = {}
    for configured_path in paths:
        try:
            path = Path(configured_path).expanduser().resolve(strict=True)
            key = f"disk:{path.stat().st_dev}"
        except (OSError, RuntimeError) as error:
            LOG.warning("Disk sample unavailable for %r: %s", configured_path, error)
            continue
        if key in disks and disks[key]["free_pct"] is not None:
            continue
        mount = next((mount for mount in mounts if path.is_relative_to(mount)), path)
        disk = disks.setdefault(key, {"path": str(mount), "free_pct": None})
        try:
            volume = os.statvfs(path)
            if volume.f_blocks:
                disk.update(path=str(mount), free_pct=100 * volume.f_bavail / volume.f_blocks,
                            free_bytes=volume.f_bavail * volume.f_frsize,
                            total_bytes=volume.f_blocks * volume.f_frsize)
        except OSError as error:
            LOG.warning("Disk sample unavailable for %r: %s", configured_path, error)
    return disks


def socket_available(path):
    try:
        if not stat.S_ISSOCK(path.stat().st_mode):
            return False
        with socket.socket(socket.AF_UNIX) as connection:
            connection.settimeout(0.2)
            connection.connect(str(path))
        return True
    except OSError:
        return False


def resolve_session(directory=Path("/tmp/.X11-unix"), runtime_root=Path("/tmp")):
    inherited = os.environ.get("DISPLAY", "")
    match = re.fullmatch(r"(?:unix)?:([0-9]+)(?:\.[0-9]+)?", inherited)
    display, number = None, None
    if match and socket_available(directory / f"X{match[1]}"):
        display, number = inherited, match[1]
    else:
        candidates = []
        for path in directory.glob("X*"):
            if re.fullmatch(r"X[0-9]+", path.name):
                try:
                    candidates.append((path.stat().st_mtime_ns, path))
                except OSError:
                    continue
        for _, path in sorted(candidates, reverse=True):
            if socket_available(path):
                number = path.name[1:]
                display = f":{number}"
                break

    buses = []
    if number is not None:
        buses.append(runtime_root / f"xdg-runtime-box-{number}" / "bus")
    if display == inherited or not inherited:
        address = os.environ.get("DBUS_SESSION_BUS_ADDRESS", "")
        if address.startswith("unix:path=") and ";" not in address:
            bus_path = Path(address.removeprefix("unix:path=").split(",", 1)[0])
            buses.append(bus_path)
        runtime = os.environ.get("XDG_RUNTIME_DIR")
        if runtime:
            buses.append(Path(runtime) / "bus")
    return display, next((f"unix:path={bus}" for bus in buses if socket_available(bus)), None)


async def dbus_notify(address, message):
    from dbus_next import Message, MessageType
    from dbus_next.aio import MessageBus

    bus = MessageBus(bus_address=address)
    try:
        async with asyncio.timeout(2):
            await bus.connect()
            service = "org.freedesktop.Notifications"
            owner = await bus.call(Message(
                destination="org.freedesktop.DBus", path="/org/freedesktop/DBus",
                interface="org.freedesktop.DBus", member="GetNameOwner",
                signature="s", body=[service]))
            if owner.message_type != MessageType.METHOD_RETURN:
                return False
            reply = await bus.call(Message(
                destination=owner.body[0], path="/org/freedesktop/Notifications",
                interface=service, member="Notify", signature="susssasa{sv}i",
                body=["Headroom", 0, "", "Headroom", message, [], {}, -1]))
            return reply.message_type == MessageType.METHOD_RETURN
    finally:
        bus.disconnect()


class Delivery:
    def __init__(self, settings):
        self.settings = settings
        self.popups = []

    def send(self, message):
        if not self.settings["desktop"]:
            return "desktop-disabled"
        display, bus = resolve_session()
        if bus:
            try:
                if asyncio.run(dbus_notify(bus, message)):
                    return "dbus"
            except Exception:
                # The optional dependency or session may disappear between checks.
                LOG.debug("D-Bus notification unavailable")
        self.popups = [popup for popup in self.popups if popup.poll() is None]
        if display:
            if len(self.popups) >= self.settings["max_popups"]:
                return "popup-limit"
            env = os.environ.copy()
            env["DISPLAY"] = display
            try:
                popup = subprocess.Popen(
                    ["xmessage", "-center", "-timeout", str(self.settings["xmessage_timeout"]),
                     "-title", "Headroom", message],
                    env=env, start_new_session=True, stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                self.popups.append(popup)
                return "xmessage-launched"
            except OSError:
                LOG.debug("xmessage unavailable")
        return "log-only"


class Monitor:
    def __init__(self, config, delivery=None, proc=Path("/proc"), persistent=True):
        self.config = config
        self.paths = {key: Path(value).expanduser() for key, value in config["paths"].items()}
        self.proc = proc
        self.delivery = delivery if delivery is not None else Delivery(config["notification"])
        self.quota_error = False
        self.states = {}
        self.last_alert = None
        try:
            saved = read_json(self.paths["state"])
            self.states = {key: State(**value) for key, value in saved["states"].items()}
            self.last_alert = saved.get("last_alert")
        except FileNotFoundError:
            pass
        except (OSError, ValueError, TypeError, AttributeError, KeyError):
            LOG.warning("Could not load saved state")
        self.persistent = persistent

    def save(self):
        write_json(self.paths["state"], {
            "states": {key: vars(state) for key, state in self.states.items()},
            "last_alert": self.last_alert,
        })

    def alert(self, key, level, message, now, send=True):
        timestamp = datetime.fromtimestamp(now).astimezone().isoformat(timespec="seconds")
        # JSON quoting keeps each key and message on a single log line.
        outcome = self.delivery.send(message) if send else "rate-limited"
        path = self.paths["alerts"]
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with path.open("a", encoding="utf-8") as log:
            log.write(f"{timestamp} {level} {json.dumps(key)} {json.dumps(message)} {outcome}\n")
        self.last_alert = {"timestamp": timestamp, "level": level, "key": key,
                           "message": message, "delivery": outcome}

    def update(self, key, kind, levels, detail, now, reset=None):
        state = self.states.setdefault(key, State())
        previous_reset = state.consumed_reset
        state.rearm(reset, now)
        if previous_reset != state.consumed_reset:
            LOG.info("Quota reset rearmed %s", json.dumps(key))
        clear = self.config["hysteresis"]
        former = state.advance(*levels, clear["enter_samples"], clear["exit_samples"])
        if former is None:
            return
        labels = LABELS[kind]
        message = f"{key} {labels[former]} → {labels[state.level]} ({detail})"
        LOG.info("%s", message.replace("\n", "\\n").replace("\r", "\\r"))
        settings = self.config["notification"]
        interval = settings["rate_limit_minutes"] * 60
        wants_alert = state.level > former or (state.level == 0 and settings["recovery"])
        if wants_alert:
            send = state.notified_at is None or now - state.notified_at >= interval
            if send:
                state.notified_at = now
            # Record the alert decision before delivery so a crash cannot replay it.
            self.save()
            self.alert(key, labels[state.level], message, now, send)

    def quotas(self):
        settings = self.config["quota"]
        if settings["enabled"]:
            try:
                return parse_usage(read_json(Path(settings["usage_json"]).expanduser()))
            except (OSError, ValueError):
                if not self.quota_error:
                    LOG.info("Quota data missing or unreadable")
                    self.quota_error = True
        return {}

    def sample(self):
        now = time.time()
        memory = parse_memory((self.proc / "meminfo").read_text())
        try:
            psi = (self.proc / "pressure/memory").read_text()
        except OSError:
            psi = ""
        memory.update(parse_psi(psi))

        disks = disk_samples(self.config["disk"]["paths"], self.proc)

        quotas = self.quotas()
        top = top_processes(self.config["top_n"], self.proc)
        if self.persistent:
            self.update("memory", "memory", memory_levels(memory, self.config),
                        f"{memory['available_pct']:.1f}% available, "
                        f"PSI some {memory['some_avg10']}, full {memory['full_avg10']}", now)
            for key, state in self.states.items():
                if key.startswith("disk:") and key not in disks:
                    state.samples = 0
            for key, disk in disks.items():
                self.update_disk(key, disk, now)
            self.update_quotas(quotas, now)
            self.save()

        snapshot = {
            "timestamp": datetime.fromtimestamp(now).astimezone().isoformat(timespec="seconds"),
            "memory": memory, "disk": disks, "quota": quotas, "top_processes": top,
            "states": {
                key: LABELS[key.split(":", 1)[0]][self.states.get(key, State()).level]
                for key in ("memory", *disks, *(f"quota:{key}" for key in quotas))
                if self.persistent or key in self.states
            },
            "last_alert": self.last_alert,
        }
        if self.persistent:
            write_json(self.paths["status"], snapshot)
        return snapshot

    def update_disk(self, key, disk, now):
        pct = disk["free_pct"]
        if pct is None:
            if key in self.states:
                self.states[key].samples = 0
            return
        settings, clear = self.config["disk"], self.config["hysteresis"]
        levels = (severity(pct < settings["critical_pct"], pct < settings["low_pct"]),
                  severity(pct < clear["clear_critical_pct"], pct < clear["clear_low_pct"]))
        self.update(key, "disk", levels, f"{disk['path']}: {pct:.1f}% free", now)

    def update_quotas(self, quotas, now):
        settings = self.config["quota"]
        critical, warn = settings["critical_left_pct"], settings["warn_left_pct"]
        margin = settings["clear_margin"]
        for key, state in self.states.items():
            if key.startswith("quota:") and key[6:] not in quotas:
                state.samples = 0
        for plan_id, plan in quotas.items():
            pct = plan["left_pct"]
            levels = (severity(pct <= critical, pct <= warn),
                      severity(pct <= critical + margin, pct <= warn + margin))
            self.update(f"quota:{plan_id}", "quota", levels, f"{pct:g}% left",
                        now, plan["reset_at"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=CONFIG_PATH)
    parser.add_argument("command", choices=("run", "once", "status", "top", "test-notify"))
    args = parser.parse_args()
    try:
        config = load_config(args.config)
        if args.command == "status":
            try:
                print(json.dumps(read_json(Path(config["paths"]["status"]).expanduser()), indent=2))
            except FileNotFoundError:
                parser.exit(1, "No Headroom snapshot yet.\n")
        elif args.command == "top":
            print(json.dumps(top_processes(config["top_n"]), indent=2))
        elif args.command == "once":
            print(json.dumps(Monitor(config, persistent=False).sample(), indent=2))
        elif args.command == "test-notify":
            print(Delivery(config["notification"]).send("Headroom test notification"))
        else:
            log_path = Path(config["paths"]["monitor"]).expanduser()
            lock_dir = STATE_DIR.expanduser()
            lock_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
            with (lock_dir / "run.lock").open("a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    parser.exit(1, "Headroom is already running.\n")
                log_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                handler = RotatingFileHandler(log_path, maxBytes=1_048_576, backupCount=3,
                                              encoding="utf-8")
                try:
                    handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
                    LOG.addHandler(handler)
                    LOG.setLevel(logging.INFO)
                    monitor = Monitor(config)
                    while True:
                        monitor.sample()
                        time.sleep(config["interval_seconds"])
                finally:
                    LOG.removeHandler(handler)
                    handler.close()
    except (OSError, ValueError) as error:
        parser.exit(1, f"Headroom: {error}\n")
    except KeyboardInterrupt:
        return


if __name__ == "__main__":
    main()
