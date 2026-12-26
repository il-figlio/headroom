import json
import tempfile
import unittest
from copy import deepcopy
import os
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from linux import headroom_linux as headroom

MEMINFO = """MemTotal:       10000 kB
MemFree:          200 kB
MemAvailable:     900 kB
SwapTotal:          0 kB
"""
PSI = """some avg10=5.00 avg60=1.00 avg300=0.10 total=100000
full avg10=1.00 avg60=0.20 avg300=0.02 total=20000
"""
PROCESS = """Name:	worker
State:	S (sleeping)
Uid:	42	42	42	42
VmRSS:	  1200 kB
"""


class ParsingTests(unittest.TestCase):
    def test_config(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.toml"
            defaults = headroom.load_config(path)
            self.assertEqual(headroom.load_config(Path(__file__).with_name("headroom.example.toml")),
                             defaults)
            self.assertFalse(defaults["quota"]["enabled"])
            path.write_text('interval_seconds = 0.5\n[disk]\npath = "/tmp"\n')
            config = headroom.load_config(path)
            self.assertEqual(config["disk"], {"paths": ["/tmp"], "critical_pct": 5, "low_pct": 10})
            self.assertEqual(config["interval_seconds"], 0.5)
            path.write_text('[disk]\npath = "/tmp"\npaths = ["~", "/var/tmp"]\n')
            self.assertEqual(headroom.load_config(path)["disk"]["paths"], ["~", "/var/tmp"])
            for invalid in ('[]', '[""]', '[42]', '"/tmp"'):
                with self.subTest(paths=invalid):
                    path.write_text(f"[disk]\npaths = {invalid}\n")
                    with self.assertRaises(ValueError):
                        headroom.load_config(path)
            path.write_text("interval_seconds = 0")
            with self.assertRaises(ValueError):
                headroom.load_config(path)

    def test_xdg_paths_and_quota_opt_in(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            env = {"HOME": str(root), "XDG_CONFIG_HOME": str(root / "config"),
                   "XDG_STATE_HOME": str(root / "state"), "XDG_DATA_HOME": str(root / "data")}
            with patch.dict(os.environ, env, clear=True):
                path = headroom.config_path()
                self.assertEqual(path, root / "config/headroom/config.toml")
                path.parent.mkdir(parents=True)
                config = headroom.load_config(path)
                self.assertEqual(config["paths"]["status"], str(root / "state/headroom/status.json"))
                with patch.object(headroom, "read_json") as read:
                    headroom.Monitor(config, persistent=False).quotas()
                    self.assertEqual(read.call_count, 1)
                    read.assert_called_with(root / "state/headroom/state.json")
                path.write_text("[quota]\nenabled = true\n")
                usage = root / "data/headroom/usage.json"
                usage.parent.mkdir(parents=True)
                usage.write_text('{"plans": [{"id": "sample", "left": "50%"}]}')
                monitor = headroom.Monitor(headroom.load_config(path), persistent=False)
                self.assertEqual(monitor.quotas()["sample"]["left_pct"], 50)

    def test_usage(self):
        reset = "2026-12-07T19:30:00-05:00"
        plans = headroom.parse_usage({"plans": [
            {"id": "alpha", "left": "29%", "reset_at": reset, "notes": "discard"},
            {"id": "beta", "left": "0.5%", "reset_at": "unknown"},
            {"id": "gamma", "left": "unknown"},
            {"id": "delta", "left": None},
            {"id": "epsilon", "left": 29},
            {"id": "zeta", "left": "101%"},
        ]})
        self.assertEqual(plans, {
            "alpha": {"left_pct": 29, "reset_at": datetime.fromisoformat(reset).timestamp()},
            "beta": {"left_pct": 0.5, "reset_at": None},
        })
        with self.assertRaises(ValueError):
            headroom.parse_usage({"plans": None})

    def test_memory_and_psi(self):
        memory = headroom.parse_memory(MEMINFO)
        self.assertEqual(memory["available_pct"], 9)
        self.assertEqual(memory["available_kib"], 900)
        memory.update(headroom.parse_psi(PSI))
        self.assertEqual(headroom.memory_levels(memory, headroom.DEFAULTS), (2, 2))
        memory.update(headroom.parse_psi(""))
        self.assertEqual(headroom.memory_levels(memory, headroom.DEFAULTS), (1, 1))
        memory.update(available_pct=12, some_avg10=2, full_avg10=0.5)
        self.assertEqual(headroom.memory_levels(memory, headroom.DEFAULTS), (0, 2))
        memory.update(some_avg10=1.99, full_avg10=0.49)
        self.assertEqual(headroom.memory_levels(memory, headroom.DEFAULTS), (0, 0))

    def test_process_ranking_skips_unreadable_or_no_rss(self):
        self.assertEqual(headroom.parse_process(42, PROCESS),
                         {"pid": 42, "name": "worker", "uid": 42, "rss_kib": 1200})
        with tempfile.TemporaryDirectory() as directory:
            proc = Path(directory)
            for pid in (42, 7, 8, 3):
                (proc / str(pid)).mkdir()
            (proc / "42/status").write_text(PROCESS)
            (proc / "7/status").write_text(PROCESS.replace("42", "7").replace("1200", "2400"))
            (proc / "3/status").write_text("Name: kernel\n")
            with patch.object(headroom.os, "getuid", return_value=42):
                self.assertEqual([p["pid"] for p in headroom.top_processes(5, proc)], [42])


class StateTests(unittest.TestCase):
    def test_consecutive_samples_and_hysteresis(self):
        state = headroom.State()
        for raw, retained, expected in [
            (2, 2, 0), (0, 0, 0), (2, 2, 0), (1, 1, 1),
            (2, 2, 1), (2, 2, 2),
            (0, 2, 2), (0, 1, 2), (0, 0, 2), (0, 1, 1),
            (0, 0, 1), (0, 1, 1), (0, 0, 1), (0, 0, 1), (0, 0, 0),
        ]:
            with self.subTest(raw=raw, retained=retained, expected=expected):
                state.advance(raw, retained, 2, 3)
                self.assertEqual(state.level, expected)

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.config = deepcopy(headroom.DEFAULTS)
        self.config["paths"] = {name: str(self.directory / Path(path).name)
                                for name, path in self.config["paths"].items()}
        self.delivery = Mock()
        self.delivery.send.return_value = "mock"
        self.monitor = headroom.Monitor(self.config, self.delivery)

    def sample_level(self, level, now):
        self.monitor.update("memory", "memory", (level, level), "fixture", now)
        self.monitor.save()

    def test_restart_and_rate_limited_flapping(self):
        self.sample_level(2, 100)
        self.delivery.send.assert_not_called()
        self.monitor = headroom.Monitor(self.config, self.delivery)
        self.sample_level(2, 115)
        self.monitor = headroom.Monitor(self.config, self.delivery)
        for now, level in [(130, 2), (145, 0), (160, 0), (175, 0), (190, 2), (205, 2)]:
            self.sample_level(level, now)
        self.delivery.send.assert_called_once()
        alerts = (self.directory / "alerts.log").read_text().splitlines()
        self.assertEqual(len(alerts), 3)
        self.assertTrue(alerts[0].endswith("mock"))
        self.assertTrue(all(line.endswith("rate-limited") for line in alerts[1:]))
        self.monitor = headroom.Monitor(self.config, self.delivery)
        for now in (1100, 1115, 1130):
            self.sample_level(0, now)
        self.assertEqual(self.delivery.send.call_count, 2)
        self.assertEqual(self.monitor.last_alert["level"], "Normal")

    def test_quota_hysteresis_and_reset_rearms_once(self):
        self.config["notification"]["rate_limit_minutes"] = 0
        for now, left in [(10, 9), (11, 9), (12, 12), (13, 12), (14, 12),
                          (15, 21), (16, 21), (17, 21), (18, 23), (19, 23), (20, 23),
                          (21, 19), (22, 19), (30, None), (31, None), (32, 19), (33, 19)]:
            plans = {} if left is None else {
                "alpha": {"left_pct": left, "reset_at": 30 if now < 30 else 60}}
            self.monitor.update_quotas(plans, now)
            if now in (14, 17, 20):
                self.assertEqual(self.monitor.states["quota:alpha"].level, {14: 2, 17: 1, 20: 0}[now])
            if now == 31:
                self.monitor.save()
                self.monitor = headroom.Monitor(self.config, self.delivery)
        self.assertEqual(self.delivery.send.call_count, 4)
        self.assertEqual(self.monitor.states["quota:alpha"].consumed_reset, 30)

    def test_absent_quota_logged_once_and_breaks_sample_streak(self):
        self.config["quota"].update(enabled=True, usage_json=str(self.directory / "missing.json"))
        self.monitor.update_quotas({"alpha": {"left_pct": 9, "reset_at": None}}, 10)
        with self.assertLogs(headroom.LOG, "INFO") as messages:
            for now in (11, 12):
                self.monitor.update_quotas(self.monitor.quotas(), now)
        self.assertEqual(len(messages.records), 1)
        self.monitor.update_quotas({"alpha": {"left_pct": 9, "reset_at": None}}, 13)
        self.delivery.send.assert_not_called()

    def test_sampling_status_and_read_only_once(self):
        (self.directory / "meminfo").write_text(MEMINFO)
        (self.directory / "pressure").mkdir()
        (self.directory / "pressure/memory").write_text(PSI)
        (self.directory / "usage.json").write_text(json.dumps({"plans": [
            {"id": "alpha", "left": "29%", "notes": "private payload"},
            {"id": "expired", "left": "0%", "reset_at": "2000-01-01T00:00:00Z"}
        ]}))
        self.config["quota"].update(enabled=True, usage_json=str(self.directory / "usage.json"))
        self.config["disk"]["paths"] = [str(self.directory)]
        self.monitor.proc = self.directory
        self.monitor.sample()
        snapshot = self.monitor.sample()
        self.assertEqual(snapshot["states"]["memory"], "Critical")
        self.assertEqual(list(snapshot["quota"]), ["alpha"])
        self.assertEqual(snapshot["quota"]["alpha"]["left_pct"], 29)
        status = self.directory / "status.json"
        self.assertEqual(json.loads(status.read_text()), snapshot)
        self.assertNotIn("private payload", status.read_text())
        self.delivery.send.reset_mock()
        once = headroom.Monitor(self.config, self.delivery, self.directory, persistent=False)
        with patch.object(headroom, "write_json") as write:
            once.sample()
        write.assert_not_called()
        self.delivery.send.assert_not_called()

    def test_disk_devices_have_independent_states_and_mount_paths(self):
        root = self.directory / "root"
        workspace = root / "work space"
        home = root / "home"
        alias = root / "alias"
        project = workspace / "project"
        for path in (home, alias, project):
            path.mkdir(parents=True)
        (self.directory / "meminfo").write_text(MEMINFO.replace("900", "5000"))
        (self.directory / "self").mkdir()
        escaped_workspace = str(workspace).replace(" ", r"\040")
        (self.directory / "self/mountinfo").write_text(
            f"1 0 8:1 / {root} rw - ext4 /dev/a rw\n"
            f"2 1 8:2 / {escaped_workspace} rw - ext4 /dev/b rw\n"
        )
        self.config["disk"]["paths"] = list(map(str, (home, alias, project)))
        self.config["quota"]["enabled"] = False
        self.monitor.proc = self.directory
        devices = {home: 10, alias: 10, project: 20}
        actual_stat = Path.stat

        def stat(path, *args, **kwargs):
            if path in devices:
                return SimpleNamespace(st_dev=devices[path])
            return actual_stat(path, *args, **kwargs)

        with patch.object(Path, "stat", stat), patch.object(headroom.os, "statvfs") as statvfs:
            statvfs.side_effect = lambda path: SimpleNamespace(
                f_blocks=100, f_bavail=3 if path == home else 8, f_frsize=4096)
            first = self.monitor.sample()
            self.assertEqual(first["states"], {"memory": "Normal", "disk:10": "Ample",
                                               "disk:20": "Ample"})
            self.delivery.send.assert_not_called()
            snapshot = self.monitor.sample()
            once = headroom.Monitor(self.config, self.delivery, self.directory, persistent=False)
            fresh = once.sample()
            self.assertEqual([call.args[0] for call in statvfs.call_args_list], [home, project] * 3)

        self.assertEqual(snapshot["disk"]["disk:10"]["path"], str(root))
        self.assertEqual(snapshot["disk"]["disk:20"]["path"], str(workspace))
        self.assertEqual(snapshot["states"], {"memory": "Normal", "disk:10": "Critical",
                                              "disk:20": "Low"})
        self.assertEqual(json.loads((self.directory / "status.json").read_text()), snapshot)
        self.assertEqual(fresh["disk"], snapshot["disk"])
        self.assertEqual(fresh["states"], snapshot["states"])
        self.assertEqual(self.delivery.send.call_count, 2)
        for call, mount in zip(self.delivery.send.call_args_list, (root, workspace)):
            self.assertIn(f"({mount}:", call.args[0])


class SessionTests(unittest.TestCase):
    def test_explicit_session_bus_works_without_display(self):
        delivery = headroom.Delivery(headroom.DEFAULTS["notification"])
        env = {"DBUS_SESSION_BUS_ADDRESS": "unix:abstract=test", "XDG_RUNTIME_DIR": "/unused"}
        with patch.dict(os.environ, env, clear=True), patch.object(
                headroom, "dbus_notify", return_value=True) as notify:
            self.assertEqual(delivery.send("fixture"), "dbus")
            notify.assert_awaited_once_with("unix:abstract=test", "fixture")

    def test_headless_fallback(self):
        delivery = headroom.Delivery(headroom.DEFAULTS["notification"])
        with patch.dict(os.environ, {"XDG_RUNTIME_DIR": "/run/user/123"}, clear=True), patch.object(
                headroom, "dbus_notify", return_value=False) as notify, patch.object(
                headroom.subprocess, "Popen") as popen:
            self.assertEqual(delivery.send("fixture"), "log-only")
            notify.assert_awaited_once_with("unix:path=/run/user/123/bus", "fixture")
            popen.assert_not_called()

    def test_popup_uses_inherited_display_and_respects_cap(self):
        settings = deepcopy(headroom.DEFAULTS["notification"])
        settings["max_popups"] = 1
        delivery = headroom.Delivery(settings)
        env = {"DISPLAY": "localhost:10.0", "DBUS_SESSION_BUS_ADDRESS": "unix:path=/unused"}
        with patch.dict(os.environ, env, clear=True), patch.object(
                headroom, "dbus_notify", return_value=False), patch.object(
                headroom.subprocess, "Popen") as popen:
            popen.return_value.poll.return_value = None
            self.assertEqual(delivery.send("fixture"), "xmessage-launched")
            self.assertEqual(delivery.send("fixture"), "popup-limit")
            self.assertEqual(os.environ["DISPLAY"], "localhost:10.0")
        self.assertNotIn("env", popen.call_args.kwargs)
        self.assertTrue(popen.call_args.kwargs["start_new_session"])


if __name__ == "__main__":
    unittest.main()
