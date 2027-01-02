import contextlib
import io
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

from _common import LIBEXEC_DIR, REPO, load_module


class TestHal(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        import hal
        from hal import cli, health, hypr, ipc, shell, system
        from hal import help as hal_help

        cls.hal_pkg = hal
        cls.cli = cli
        cls.health = health
        cls.hal_help = hal_help
        cls.hypr = hypr
        cls.ipc = ipc
        cls.shell = shell
        cls.system = system

    def _assert_issue(self, res: dict, *needles: str) -> None:
        self.assertFalse(res["healthy"])
        self.assertTrue(
            any(all(n.lower() in i.lower() for n in needles) for i in res["issues"]),
            res["issues"],
        )

    @staticmethod
    def _make_shell_debug_log(root: Path, initial: list[dict] | None = None) -> Path:
        sd_dir = root / "shell-debug"
        sd_dir.mkdir(parents=True, exist_ok=True)
        log_path = sd_dir / "errors.jsonl"
        text = "\n".join(json.dumps(e) for e in initial) + "\n" if initial else ""
        log_path.write_text(text, encoding="utf-8")
        return log_path

    def test_monitors_valid_catches_overlaps_and_gaps(self):
        a = {"name": "eDP-1", "x": 0, "y": 0, "width": 1920, "height": 1080, "scale": 1, "transform": 0}
        b = {"name": "DP-6", "x": 1920, "y": 0, "width": 1920, "height": 1080, "scale": 1, "transform": 0}
        overlap = {"name": "DP-6", "x": 100, "y": 0, "width": 1920, "height": 1080, "scale": 1, "transform": 0}
        gap = {"name": "DP-6", "x": 2200, "y": 0, "width": 1920, "height": 1080, "scale": 1, "transform": 0}
        parked = {"name": "eDP-1", "x": -20000, "y": -20000, "width": 1920, "height": 1080, "scale": 1, "transform": 0}
        self.assertTrue(self.ipc.monitors_valid([a, b])["valid"])
        self.assertFalse(self.ipc.monitors_valid([a, overlap])["valid"])
        self.assertFalse(self.ipc.monitors_valid([a, gap])["valid"])
        self.assertTrue(self.ipc.monitors_valid([parked, b])["valid"])

    def test_power_destructive_requires_confirm(self):
        with self.assertRaises(self.hal_pkg.HalError) as ctx:
            self.system.op_power("reboot", confirm=False)
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("--confirm", str(ctx.exception))

        with self.assertRaises(self.hal_pkg.HalError) as ctx2:
            self.system.op_power("suspend", confirm=False, when_done=True)
        self.assertEqual(ctx2.exception.code, 2)

        with self.assertRaises(self.hal_pkg.HalError) as ctx3:
            self.system.op_power("logout", confirm=True, when_done=True)
        self.assertEqual(ctx3.exception.code, 2)

    def test_power_status_cancel_queue_and_sleep_blockers(self):
        raw = json.dumps(
            {
                "type": "a(ssssuu)",
                "data": [
                    [
                        ["sleep", "hypridle", "delay", "delay", 1000, 10],
                        ["idle:handle-lid-switch", "awake", "Awake mode", "block", 1000, 20],
                        ["sleep", "T3 Code", "Agents are working", "block", 1000, 30],
                    ]
                ],
            }
        )
        blockers = self.system.parse_sleep_blockers(raw)
        self.assertEqual(len(blockers), 1)
        self.assertEqual(blockers[0]["who"], "T3 Code")
        self.assertEqual(blockers[0]["label"], "T3 Code: Agents are working")

        with mock.patch.object(self.ipc, "qs_hal", return_value={"pending": "suspend", "label": "Suspending when done"}) as qs, \
             mock.patch.object(self.system, "sleep_blockers", return_value=blockers):
            rc, out, _ = self._run_cli(["--json", "power", "status"])
        self.assertEqual(rc, 0)
        snap = json.loads(out)
        self.assertEqual(snap["pending"], "suspend")
        self.assertTrue(snap["blocked"])
        self.assertEqual(snap["blockers"][0]["who"], "T3 Code")
        qs.assert_called_once_with("power", "status", "", "")

        with mock.patch.object(self.ipc, "qs_hal", return_value={"cancelled": "suspend", "pending": ""}) as qs:
            rc, out, _ = self._run_cli(["--json", "power", "cancel"])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out)["cancelled"], "suspend")
        qs.assert_called_once_with("power", "cancel", "", "")

        with mock.patch.object(self.ipc, "qs_hal", return_value={"pending": "suspend", "locked": False}) as qs:
            rc, out, _ = self._run_cli(["--json", "power", "suspend", "--when-done", "--no-lock", "--confirm"])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out)["pending"], "suspend")
        qs.assert_called_once_with("power", "queue", "suspend", "no-lock")

    def test_power_logout_dispatches_lua_exit(self):
        with mock.patch.object(self.ipc, "find_bin", return_value="/usr/bin/hyprctl"), \
             mock.patch.object(self.ipc, "run") as run_mock:
            res = self.system.op_power("logout", confirm=True)
        self.assertEqual(res, {"power": "logout", "executed": True})
        run_mock.assert_called_once_with(["/usr/bin/hyprctl", "dispatch", "hl.dsp.exit()"], check=True)

    def test_hal_run_inhibit_argv_and_child_flag_passthrough(self):
        with mock.patch.object(self.ipc, "find_bin", return_value="/usr/bin/systemd-inhibit"):
            argv = self.system.build_inhibit_argv(["claude", "--json", "--help"], who="Claude Code", why="Fixing HAL-209")
            self.assertEqual(
                argv,
                [
                    "/usr/bin/systemd-inhibit",
                    "--what=sleep",
                    "--mode=block",
                    "--who=Claude Code",
                    "--why=Fixing HAL-209",
                    "--",
                    "claude",
                    "--json",
                    "--help",
                ],
            )
            default_argv = self.system.build_inhibit_argv(["/usr/bin/cargo", "build"])
            self.assertIn("--who=cargo", default_argv)
            self.assertIn("--why=Running cargo", default_argv)

        # Child flags (--json, --help, --confirm) after the command must not be eaten by hal.
        with mock.patch.object(self.system, "op_run") as run_mock:
            rc, _, _ = self._run_cli(["run", "--who", "Codex", "--", "codex", "--json", "--help", "--confirm"])
        self.assertEqual(rc, 0)
        run_mock.assert_called_once_with(["codex", "--json", "--help", "--confirm"], who="Codex", why=None)

        with mock.patch.object(self.system, "op_run") as run_mock:
            rc, _, _ = self._run_cli(["run", "--who=Agent", "pytest", "-j", "4"])
        self.assertEqual(rc, 0)
        run_mock.assert_called_once_with(["pytest", "-j", "4"], who="Agent", why=None)

        rc, _, err = self._run_cli(["--color=never", "run"])
        self.assertEqual(rc, 2)
        self.assertIn("requires a command", err)

        rc, _, err = self._run_cli(["--color=never", "run", "--who"])
        self.assertEqual(rc, 2)
        self.assertIn("--who", err)

        rc, out, _ = self._run_cli(["run", "--help"])
        self.assertEqual(rc, 0)
        self.assertIn("Usage: hal run", out)

    def test_cli_flags_route_inline_and_spaced_options_to_ocr(self):
        with mock.patch.object(self.system, "op_ocr", return_value={"text": "ok"}) as ocr:
            rc, out, _ = self._run_cli(
                ["--json", "ocr", "region", "--geom", "0,0 100x50", "--lang=pol+eng", "--clipboard"]
            )
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out), {"text": "ok"})
        ocr.assert_called_once_with(
            "region",
            geom="0,0 100x50",
            monitor=None,
            window=None,
            lang="pol+eng",
            to_clipboard=True,
            interactive_allowed=False,
        )

    def _run_cli(self, argv: list[str]) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = self.cli.main(argv)
        return rc, out.getvalue(), err.getvalue()

    def test_cli_public_contract_help_completions_and_json_errors(self):
        rc, out, _ = self._run_cli(["--help"])
        self.assertEqual(rc, 0)
        self.assertIn("Usage: hal [OPTIONS] <COMMAND>", out)
        self.assertIn("System:", out)
        self.assertIn("Developer:", out)

        for argv, expected in (
            (["help", "lock"], "Usage: hal lock"),
            (["--help", "lock"], "Usage: hal lock"),
            (["help", "theme"], "Usage: hal theme"),
            (["help", "volume"], "Usage: hal volume"),
            (["help", "microphone"], "Usage: hal microphone"),
            (["help", "battery"], "Usage: hal battery"),
            (["help", "record"], "Usage: hal record"),
            (["help", "update"], "Usage: hal update"),
            (["help", "cleanup"], "Usage: hal cleanup"),
            (["help", "screenshot"], "Usage: hal screenshot"),
            (["help", "help"], "System:"),
        ):
            rc, out, _ = self._run_cli(argv)
            self.assertEqual(rc, 0, argv)
            self.assertIn(expected, out)

        # Committed zsh completion stays in sync with `hal --completions zsh` and covers every command.
        rc, comp_out, _ = self._run_cli(["--completions", "zsh"])
        self.assertEqual(rc, 0)
        self.assertEqual((REPO / "home/.local/share/zsh/completions/_hal").read_text(), comp_out)
        rc, listed, _ = self._run_cli(["_complete", "commands"])
        self.assertEqual(rc, 0)
        cmd_names = {ln.split(":", 1)[0] for ln in listed.splitlines() if ln.strip()}
        self.assertTrue({"window", "workspace", "panel", "volume", "microphone", "update", "cleanup", "theme", "wallpaper", "battery", "lock", "help"} <= cmd_names)
        for name in cmd_names:
            self.assertIn(f"    '{name}:", comp_out)

        # Removed abbreviations and duplicates must fail with exit 2.
        for dead in ("vol", "net", "notif", "bri", "w", "ws", "look", "prefs", "mode", "audio", "sys", "cmd", "eval", "events"):
            rc, _, _ = self._run_cli(["--color=never", dead])
            self.assertEqual(rc, 2, f"removed command '{dead}' should exit 2")

        # Missing option value fails loudly with code 2.
        rc, _, err = self._run_cli(["--color=never", "screenshot", "region", "--geom"])
        self.assertEqual(rc, 2)
        self.assertIn("--geom", err)

        # Unknown command gives structured JSON error under --json and typo suggestion in plain mode.
        rc, out, _ = self._run_cli(["--json", "windwo"])
        self.assertEqual(rc, 2)
        self.assertEqual(json.loads(out)["ok"], False)
        rc, _, err = self._run_cli(["--color=never", "windwo"])
        self.assertEqual(rc, 2)
        self.assertIn("window", err)

    def test_cli_state_health_and_bare_reads_through_main(self):
        fake_mon = {"name": "eDP-1", "x": 0, "y": 0, "width": 1920, "height": 1080, "scale": 1, "transform": 0, "focused": True, "dpmsStatus": True, "activeWorkspace": {"name": "1"}}
        with mock.patch.object(self.ipc, "hypr_json", side_effect=lambda c, **_kw: [fake_mon] if c == "monitors" else []), \
             mock.patch.object(self.ipc, "qs_hal", return_value={"panel": "none"}):
            rc, out, _ = self._run_cli(["state", "--json"])
            self.assertEqual(rc, 0)
            self.assertEqual(json.loads(out)["hyprland"]["monitors"][0]["name"], "eDP-1")
            rc_win, out_win, _ = self._run_cli(["window", "--json"])
            self.assertEqual(rc_win, 0)
            self.assertEqual(json.loads(out_win), [])

        with mock.patch.object(self.health, "op_health", return_value={"healthy": True, "issues": []}):
            rc, out, _ = self._run_cli(["health", "--json"])
            self.assertEqual(rc, 0)
            self.assertTrue(json.loads(out)["healthy"])
        with mock.patch.object(self.health, "op_health", return_value={"healthy": False, "issues": ["quickshell hal IPC unavailable"]}):
            rc, out, _ = self._run_cli(["health", "--json"])
            self.assertEqual(rc, 1)
            self.assertFalse(json.loads(out)["healthy"])

    def test_cli_natural_english_volume_microphone_theme_and_focus(self):
        theme_calls: list[tuple[str, str, tuple[str, ...]]] = []
        ipc_calls: list[tuple[Any, ...]] = []
        with mock.patch.object(self.shell, "op_theme", side_effect=lambda a="status", t="", e=(): (theme_calls.append((a, t, e)), {"ok": True})[1]), \
             mock.patch.object(self.ipc, "qs_hal", side_effect=lambda *args, **_kw: (ipc_calls.append(args), {"ok": True})[1]), \
             mock.patch.object(self.cli, "ALERT_SETTLE_SEC", 0), \
             mock.patch.object(self.health, "collect_alerts", return_value=[]):
            for argv in (
                ["theme"],
                ["theme", "catppuccin"],
                ["theme", "accent", "reset"],
                ["volume", "+5"],
                ["volume", "unmute"],
                ["microphone", "80"],
                ["focus", "25m"],
                ["focus", "1h", "30"],
            ):
                rc, _, err = self._run_cli(argv)
                self.assertEqual(rc, 0, (argv, err))
        self.assertEqual(theme_calls, [("status", "", ()), ("catppuccin", "", ()), ("accent", "reset", ())])
        self.assertEqual(
            ipc_calls,
            [
                ("audio", "vol", "+5", ""),
                ("audio", "mute", "off", ""),
                ("audio", "mic", "80", ""),
                ("mode", "focus", "on", "25"),
                ("mode", "focus", "on", "90"),
            ],
        )

    _NORMAL_MON = {"name": "eDP-1", "x": 0, "y": 0, "width": 1920, "height": 1080, "scale": 1, "transform": 0, "solitaryBlockedBy": ["WINDOWED", "CANDIDATE"]}
    _NORMAL_BINDS = [
        {"modmask": 0, "key": "switch:on:Lid Switch", "has_description": False, "description": "", "dispatcher": "function: 0x1"},
        {"modmask": 64, "key": "B", "has_description": True, "description": "Apps & Launcher: Browser", "dispatcher": "HL.Dispatcher(exec_cmd)"},
        {"modmask": 64, "key": "Q", "has_description": True, "description": "Windows: Close window", "dispatcher": "HL.Dispatcher(close)"},
        {"modmask": 64, "key": "M", "has_description": True, "description": "Windows: Toggle floating", "dispatcher": "function: 0x2"},
    ]

    @staticmethod
    def _cp(argv, rc: int = 0, stdout: bytes = b"", stderr: bytes = b"") -> subprocess.CompletedProcess[bytes]:
        return subprocess.CompletedProcess(argv, rc, stdout=stdout, stderr=stderr)

    def _run_health(
        self, *, monitors=None, binds=None, procs=None, summary=None, errors=None, run_fn=None, live_shell=None, use_daemon=True
    ) -> dict:
        hypr_map = {"monitors": [self._NORMAL_MON] if monitors is None else monitors, "binds": self._NORMAL_BINDS if binds is None else binds}
        ps = [self.health._ProcInfo(pid=101, ppid=1, comm="quickshell", argv=("/usr/bin/quickshell", "--no-duplicate"))] if procs is None else procs
        with tempfile.TemporaryDirectory(prefix="test-hal-health-") as td:
            state = Path(td) if use_daemon else Path(td) / "missing"
            if use_daemon:
                if errors:
                    self._make_shell_debug_log(state, errors)
                else:
                    (state / "shell-debug").mkdir(parents=True, exist_ok=True)
                (state / "shell-debug/summary.json").write_text(
                    json.dumps(summary or {"errors": 0, "warnings": 0, "unique": 0}), encoding="utf-8"
                )
            live_ctx = mock.patch.object(self.health, "_live_shell_qml", return_value=live_shell) if live_shell is not None else contextlib.nullcontext()
            with mock.patch.multiple(
                self.ipc,
                state_dir=mock.Mock(return_value=state),
                run=mock.Mock(side_effect=run_fn or (lambda argv, **_kw: self._cp(argv))),
                find_bin=mock.Mock(side_effect=lambda n: n),
                libexec=mock.Mock(return_value="shell-debug"),
                qs_hal=mock.Mock(return_value={"active": ""}),
                hypr_json=mock.Mock(side_effect=hypr_map.get),
            ), mock.patch.object(self.health, "_iter_user_processes", return_value=ps), live_ctx:
                return self.health.op_health()

    def _run_reload(self, td: Path, argv: list[str], *, run_fn=None, socket_path=None, socket_query=None) -> tuple[int, str, str]:
        ipc_kw = {
            "state_dir": mock.Mock(return_value=td),
            "hypr_socket_path": mock.Mock(return_value=socket_path),
            "find_bin": mock.Mock(side_effect=lambda n: n),
            "run": mock.Mock(side_effect=run_fn or (lambda a, **_kw: self._cp(a))),
        }
        if socket_query is not None:
            ipc_kw["hypr_socket_query"] = mock.Mock(return_value=socket_query)
        with mock.patch.multiple(self.ipc, **ipc_kw), \
             mock.patch.multiple(self.health, _wait_hal_ipc=mock.Mock(return_value=True), RELOAD_SETTLE_SEC=0.0), \
             mock.patch.object(self.health.time, "sleep"):
            return self._run_cli(argv)

    def test_op_health_folds_shell_debug_live_errors_from_daemon_and_scan_fallback(self):
        events = [
            {"fingerprint": "fp1", "severity": "error", "source": "quickshell", "location": "Audio.qml:42", "message": "TypeError: boom"},
            {"fingerprint": "fp1", "severity": "error", "source": "quickshell", "location": "Audio.qml:42", "message": "TypeError: boom"},
            {"fingerprint": "fp2", "severity": "warning", "source": "quickshell", "location": "Bar.qml:10", "message": "Binding loop"},
            {"fingerprint": "fp3", "severity": "error", "source": "systemd", "location": "foo.service", "message": "unit failed"},
        ]

        def fake_run(argv, **_kw):
            if argv[:3] == ["systemctl", "--user", "--failed"]:
                return self._cp(argv, stdout=b"foo.service loaded failed\n")
            return self._cp(argv)

        res = self._run_health(summary={"errors": 2, "warnings": 1, "unique": 2}, errors=events, run_fn=fake_run)
        self._assert_issue(res, "Audio.qml:42", "×2")
        self.assertEqual(res["runtimeErrors"]["source"], "daemon")
        # Failed systemd unit is reported once (not duplicated via runtimeErrors).
        self.assertEqual(sum("foo.service" in i for i in res["issues"]), 1)

        # Fallback to `shell-debug scan --json` when daemon is inactive, even with >15 prior warnings.
        warnings = [
            {"severity": "warning", "source": "quickshell", "location": f"W{i}.qml:1", "message": "warn", "count": 1}
            for i in range(20)
        ]
        scan_payload = json.dumps(
            {"items": warnings + [{"severity": "error", "source": "quickshell", "location": "LookView.qml:9", "message": "ReferenceError: x", "count": 1}]}
        ).encode("utf-8")

        def make_scan_run(scan_result: subprocess.CompletedProcess[bytes]):
            def _run(argv, **_kw):
                if argv[:3] == ["systemctl", "--user", "is-active"]:
                    return self._cp(argv, rc=3)
                if len(argv) >= 2 and argv[1] == "scan":
                    return scan_result
                return self._cp(argv)

            return _run

        res_scan = self._run_health(use_daemon=False, run_fn=make_scan_run(self._cp(["shell-debug", "scan"], stdout=scan_payload)))
        self._assert_issue(res_scan, "LookView.qml:9")
        self.assertEqual(res_scan["runtimeErrors"]["source"], "scan")

        # Scan failures must surface as unhealthy rather than silently green.
        res_fail = self._run_health(use_daemon=False, run_fn=make_scan_run(self._cp(["shell-debug", "scan"], rc=1, stderr=b"journalctl failed")))
        self._assert_issue(res_fail, "shell-debug scan failed")
        self.assertEqual(res_fail["runtimeErrors"]["source"], "error")

    def test_op_health_detects_configerror_and_emergency_mode(self):
        cfg_err_mon = {**self._NORMAL_MON, "solitaryBlockedBy": ["WINDOWED", "CONFIGERROR"]}
        emergency_binds = [
            {"modmask": 64, "key": "Q", "has_description": False, "description": "", "dispatcher": "function: 0x1"},
            {"modmask": 64, "key": "R", "has_description": False, "description": "", "dispatcher": "HL.Dispatcher(exec_cmd)"},
            {"modmask": 64, "key": "M", "has_description": False, "description": "", "dispatcher": "HL.Dispatcher(exit)"},
        ]
        healthy_procs = [
            self.health._ProcInfo(pid=101, ppid=1, comm="quickshell", argv=("/usr/bin/quickshell", "--no-duplicate")),
            self.health._ProcInfo(pid=102, ppid=50, comm="qs", argv=("/usr/bin/qs", "ipc", "call", "hal", "panel", "status", "", "")),
            self.health._ProcInfo(pid=103, ppid=50, comm="journalctl", argv=("journalctl", "--user", "-u", "quickshell.service", "-f")),
        ]

        ok = self._run_health(procs=healthy_procs)
        self.assertTrue(ok["healthy"], ok["issues"])
        self.assertEqual(ok["monitorConfigErrors"], [])
        self.assertFalse(ok["emergencyMode"]["active"])

        res_cfg = self._run_health(monitors=[cfg_err_mon], procs=healthy_procs)
        self._assert_issue(res_cfg, "CONFIGERROR", "eDP-1")
        self.assertEqual(res_cfg["monitorConfigErrors"], ["eDP-1"])

        res_emg = self._run_health(binds=emergency_binds, procs=healthy_procs)
        self._assert_issue(res_emg, "emergency mode")
        self.assertTrue(res_emg["emergencyMode"]["active"])

        res_empty = self._run_health(binds=[], procs=healthy_procs)
        self._assert_issue(res_empty, "no keybinds")
        self.assertTrue(res_empty["emergencyMode"]["active"])

    def test_op_health_flags_runtime_warnings(self):
        res = self._run_health(
            summary={"errors": 0, "warnings": 3, "unique": 1},
            errors=[{"severity": "warn", "source": "quickshell", "location": "IconImage.qml:59", "message": "Cannot open icon", "fingerprint": "w1"}],
        )
        self._assert_issue(res, "runtime warn", "IconImage.qml:59")

    def test_op_health_detects_duplicate_and_stale_quickshell_processes(self):
        Proc = self.health._ProcInfo
        with tempfile.TemporaryDirectory(prefix="test-hal-health-qs-") as td:
            root = Path(td)
            live_shell = root / "live/home/.config/quickshell/shell.qml"
            live_shell.parent.mkdir(parents=True)
            live_shell.write_text("// live\n", encoding="utf-8")
            other_shell = root / "other/home/.config/quickshell/shell.qml"
            other_shell.parent.mkdir(parents=True)
            other_shell.write_text("// other\n", encoding="utf-8")
            deleted_shell = root / "deleted/home/.config/quickshell/shell.qml"

            def run_with_procs(procs):
                return self._run_health(procs=procs, live_shell=live_shell.resolve())

            # Normal systemd service + concurrent IPC call + journalctl + child helper: zero false positives.
            clean = run_with_procs([
                Proc(pid=201, ppid=1, comm="quickshell", argv=("/usr/bin/quickshell", "--no-duplicate")),
                Proc(pid=202, ppid=201, comm="udevadm", argv=("udevadm", "monitor")),
                Proc(pid=203, ppid=99, comm="qs", argv=("/usr/bin/qs", "ipc", "call", "hal", "panel", "status", "", "")),
                Proc(pid=204, ppid=99, comm="qs", argv=("qs", "list", "--all")),
                Proc(pid=205, ppid=99, comm="journalctl", argv=("journalctl", "--user", "-u", "quickshell.service")),
            ])
            self.assertTrue(clean["healthy"], clean["issues"])
            self.assertEqual(clean["quickshellProcesses"]["count"], 1)

            # Explicit -p pointing at the live checkout directory stays healthy.
            live_dir = run_with_procs([Proc(pid=210, ppid=1, comm="qs", argv=("qs", "-p", str(live_shell.parent)))])
            self.assertTrue(live_dir["healthy"], live_dir["issues"])

            # Duplicate Quickshell instances in the same session fail health.
            dup = run_with_procs([
                Proc(pid=301, ppid=1, comm="quickshell", argv=("/usr/bin/quickshell", "--no-duplicate")),
                Proc(pid=302, ppid=1, comm="qs", argv=("qs", "--no-duplicate")),
            ])
            self._assert_issue(dup, "multiple quickshell", "301", "302")
            self.assertEqual(dup["quickshellProcesses"]["count"], 2)

            # Quickshell in another session's XDG_RUNTIME_DIR (e.g. hal sandbox) is ignored.
            with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": "/run/user/1000"}):
                scoped = run_with_procs([
                    Proc(pid=310, ppid=1, comm="quickshell", argv=("/usr/bin/quickshell", "--no-duplicate"), runtime_dir="/run/user/1000"),
                    Proc(pid=311, ppid=1, comm="quickshell", argv=("/usr/bin/quickshell", "-p", str(other_shell.parent)), runtime_dir="/tmp/hs-test/r"),
                ])
            self.assertTrue(scoped["healthy"], scoped["issues"])
            self.assertEqual(scoped["quickshellProcesses"]["count"], 1)

            # Stray qs -p pointing at a deleted path fails health.
            deleted = run_with_procs([Proc(pid=401, ppid=1, comm="qs", argv=("qs", "-p", str(deleted_shell)))])
            self._assert_issue(deleted, "401", "deleted or missing")

            # Stray qs -p pointing at a non-live checkout (including relative path via cwd) fails health.
            non_live = run_with_procs([
                Proc(pid=501, ppid=1, comm="qs", argv=("qs", "-p", "home/.config/quickshell/shell.qml"), cwd=str(root / "other")),
            ])
            self._assert_issue(non_live, "501", "non-live checkout")

    def test_numeric_arg_validation(self):
        with self.assertRaises(self.hal_pkg.HalError) as ctx:
            self.hypr.op_window("resize", "abc", "100")
        self.assertEqual(ctx.exception.code, 2)

        rc, _, err = self._run_cli(["--color=bogus", "state"])
        self.assertEqual(rc, 2)
        self.assertIn("--color", err)

    def test_window_float_accepts_mode_before_or_after_selector(self):
        dispatched: list[str] = []
        with mock.patch.object(self.hypr, "_resolve_window_address", side_effect=lambda s: f"address:{s or 'active'}"), \
             mock.patch.object(self.ipc, "hypr_dispatch", side_effect=dispatched.append):
            self.assertEqual(self.hypr.op_window("float", "on", "firefox")["float"], "enable")
            self.assertEqual(self.hypr.op_window("float", "on", "firefox")["window"], "address:firefox")
            self.assertEqual(self.hypr.op_window("float", "firefox", "off")["float"], "disable")
            self.assertEqual(self.hypr.op_window("float", "firefox", "off")["window"], "address:firefox")
            self.assertEqual(self.hypr.op_window("float", "firefox")["float"], "toggle")
            self.assertEqual(self.hypr.op_window("float", "on")["window"], "address:active")
            with self.assertRaises(self.hal_pkg.HalError):
                self.hypr.op_window("float", "bogus", "firefox")

    def test_window_swap_dispatches_lua_direction_key(self):
        dispatched: list[str] = []
        with mock.patch.object(self.ipc, "hypr_dispatch", side_effect=dispatched.append):
            self.assertEqual(self.hypr.op_window("swap", "left"), {"swapped": "left"})
            self.assertEqual(self.hypr.op_window("swap", "r"), {"swapped": "right"})
            self.assertEqual(self.hypr.op_window("swap", "u"), {"swapped": "up"})
            self.assertEqual(self.hypr.op_window("swap", "down"), {"swapped": "down"})
            with self.assertRaises(self.hal_pkg.HalError):
                self.hypr.op_window("swap", "sideways")
        self.assertEqual(
            dispatched,
            [
                'hl.dsp.window.swap({ direction = "left" })',
                'hl.dsp.window.swap({ direction = "right" })',
                'hl.dsp.window.swap({ direction = "up" })',
                'hl.dsp.window.swap({ direction = "down" })',
            ],
        )

    def test_op_monitor_disable_and_enable_guards_last_active(self):
        dispatches: list[str] = []
        two = [
            {"name": "eDP-1", "description": "Panel", "x": 0, "y": 0, "width": 1920, "height": 1080, "refreshRate": 60, "scale": 1, "disabled": False},
            {"name": "DP-7", "description": "Ext", "x": 1920, "y": 0, "width": 1920, "height": 1080, "refreshRate": 60, "scale": 0.9, "disabled": False},
        ]
        one = [two[0], {**two[1], "disabled": True}]
        with mock.patch.object(self.ipc, "hypr_json", return_value=two), \
             mock.patch.object(self.ipc, "hypr_dispatch", side_effect=dispatches.append):
            res = self.hypr.op_monitor("disable", "DP-7")
            self.assertTrue(res["disabled"])
            self.assertIn('workspaces").disable("desc:Ext")', dispatches[-1])
        with mock.patch.object(self.ipc, "hypr_json", return_value=one), \
             mock.patch.object(self.ipc, "hypr_dispatch", side_effect=dispatches.append):
            with self.assertRaises(self.hal_pkg.HalError):
                self.hypr.op_monitor("disable", "eDP-1")
            res_en = self.hypr.op_monitor("enable", "DP-7")
            self.assertFalse(res_en["disabled"])
            self.assertIn("disabled = false", dispatches[-1])

    def test_op_battery_status_and_care(self):
        state_snap = {
            "battery": {"present": True, "percent": 78, "status": "Discharging"},
            "modes": {"batteryCare": True, "batteryCareSupported": True},
        }
        with mock.patch.object(self.ipc, "qs_hal", return_value=state_snap):
            res = self.shell.op_battery("status")
        self.assertEqual(res["percent"], 78)
        self.assertTrue(res["care"])
        self.assertTrue(res["careSupported"])

        with mock.patch.object(self.ipc, "qs_hal", return_value={"batteryCare": False, "batteryCareSupported": True}), \
             mock.patch.object(self.ipc, "libexec", return_value="/libexec/battery-care"), \
             mock.patch.object(self.ipc, "run") as run_mock:
            toggled = self.shell.op_battery("care", "on")
        self.assertTrue(toggled["batteryCare"])
        run_mock.assert_called_once_with(["/libexec/battery-care", "on"], check=True)

    def test_bare_hal_prints_grouped_help_and_fmt_renders_clean_tables(self):
        rc, out, _ = self._run_cli([])
        self.assertEqual(rc, 0)
        self.assertIn("System:", out)
        self.assertIn("Developer:", out)
        from hal import fmt

        rendered = fmt._fmt_generic(
            {
                "status": "ok",
                "dns": {"preset": "cloudflare", "servers": ["1.1.1.1"]},
                "items": [
                    {"name": "alpha", "active": True, "ready": False},
                    {"name": "beta", "active": False, "ready": False},
                ],
            },
            fmt.Style("never"),
        )
        self.assertIn("\n\ndns\n", rendered)
        self.assertIn("\n\nitems (2)\n", rendered)
        self.assertNotIn("{", rendered)
        self.assertNotIn("ready", rendered)

    def test_op_network_tailscale_status_reads_without_toggling(self):
        seen: list[list[str]] = []

        def fake_run(argv, **_kw):
            seen.append(argv)
            return self._cp(argv, stdout=b'{"tailscale": {"connected": true}}\n')

        with mock.patch.object(self.ipc, "libexec", return_value="/libexec/network"), \
             mock.patch.object(self.ipc, "run", side_effect=fake_run):
            res = self.system.op_network("tailscale", "status")
        self.assertEqual(seen, [["/libexec/network", "status"]])
        self.assertTrue(res["tailscale"]["connected"])

    def test_op_clipboard_list_widens_preview_before_subcommand(self):
        long_text = "x" * 250
        seen_argv: list[list[str]] = []

        def fake_run(argv, **_kw):
            seen_argv.append(argv)
            return self._cp(argv, stdout=f"7\t{long_text}\n".encode())

        with mock.patch.object(self.ipc.shutil, "which", side_effect=lambda c: f"/usr/bin/{c}"), \
             mock.patch.object(self.ipc, "run", side_effect=fake_run):
            res = self.system.op_clipboard("list", "5")
        self.assertEqual(seen_argv, [["/usr/bin/cliphist", "-preview-width", "500", "list"]])
        self.assertEqual(res["items"], [{"id": "7", "preview": long_text}])

    def test_op_media_blocks_playback_starting_actions_while_shell_locked(self):
        with tempfile.TemporaryDirectory(prefix="test-hal-media-lock-") as td:
            rt = Path(td)
            sentinel = rt / "quickshell-locked"
            sentinel.write_text("1\n", encoding="utf-8")

            with mock.patch.object(self.ipc, "runtime_dir", return_value=rt), \
                 mock.patch.object(self.ipc, "qs_hal", return_value={"ok": True}) as qs_mock:
                for act in ("play", "PLAY", "toggle", "play-pause", "next", "prev", "previous", "seek"):
                    with self.assertRaises(self.hal_pkg.HalError) as ctx:
                        self.shell.op_media(act, "10" if act == "seek" else "")
                    self.assertIn("locked", str(ctx.exception))
                qs_mock.assert_not_called()

                # Read-only status and pause still pass through while locked.
                self.shell.op_media("status")
                self.shell.op_media("pause")
                self.assertEqual(
                    qs_mock.call_args_list,
                    [
                        mock.call("audio", "media", "status", ""),
                        mock.call("audio", "media", "pause", ""),
                    ],
                )

                # Once unlocked, playback actions reach Quickshell IPC normally.
                sentinel.unlink()
                qs_mock.reset_mock()
                self.shell.op_media("play")
                self.shell.op_media("toggle")
                self.shell.op_media("next")
                self.assertEqual(
                    qs_mock.call_args_list,
                    [
                        mock.call("audio", "media", "play", ""),
                        mock.call("audio", "media", "toggle", ""),
                        mock.call("audio", "media", "next", ""),
                    ],
                )

    def test_alert_cursor_delta_reads_truncation_rotation_and_corrupt_lines(self):
        with tempfile.TemporaryDirectory(prefix="test-hal-cursor-") as td:
            old_ev = {"fingerprint": "old", "source": "quickshell", "severity": "error", "location": "Old.qml:1", "message": "old"}
            log_path = self._make_shell_debug_log(Path(td), [old_ev])

            cursor = self.health.AlertCursor(log_path, from_end=True)
            self.assertEqual(cursor.read_new(), [])

            # Appended lines (including duplicates, warn normalization, and corrupt lines) read only the delta.
            e1 = {"fingerprint": "fp1", "source": "quickshell", "severity": "error", "location": "Bar.qml:12", "message": "boom"}
            w1 = {"fingerprint": "fp2", "source": "quickshell", "severity": "warn", "location": "Audio.qml:5", "message": "loop"}
            with log_path.open("a", encoding="utf-8") as fh:
                fh.write("not valid json\n\n" + json.dumps(e1) + "\n" + json.dumps(e1) + "\n" + json.dumps(w1) + "\n")

            self.assertEqual(
                cursor.read_new(),
                [
                    {"source": "quickshell", "severity": "error", "location": "Bar.qml:12", "message": "boom", "count": 2},
                    {"source": "quickshell", "severity": "warning", "location": "Audio.qml:5", "message": "loop", "count": 1},
                ],
            )
            self.assertEqual(cursor.read_new(), [])

            # Truncation / clear resets offset so subsequent writes are read from byte 0.
            log_path.write_text("", encoding="utf-8")
            self.assertEqual(cursor.read_new(), [])
            e2 = {"fingerprint": "fp3", "source": "hyprland", "severity": "error", "location": "init.lua:9", "message": "nil"}
            log_path.write_text(json.dumps(e2) + "\n", encoding="utf-8")
            self.assertEqual(cursor.read_new(), [{"source": "hyprland", "severity": "error", "location": "init.lua:9", "message": "nil", "count": 1}])

            # Atomic file replacement (new inode, even if larger) resets offset cleanly.
            tmp_file = log_path.with_suffix(".tmp")
            e3 = {"fingerprint": "fp4", "source": "quickshell", "severity": "error", "location": "Shell.qml:44", "message": "replaced " + ("x" * 200)}
            tmp_file.write_text(json.dumps(e3) + "\n", encoding="utf-8")
            os.replace(tmp_file, log_path)
            after_replace = cursor.read_new()
            self.assertEqual(len(after_replace), 1)
            self.assertEqual(after_replace[0]["location"], "Shell.qml:44")

    def test_reload_surfaces_config_and_runtime_errors_with_nonzero_exit(self):
        with tempfile.TemporaryDirectory(prefix="test-hal-reload-") as td:
            root = Path(td)
            log_path = self._make_shell_debug_log(root)

            # Clean quickshell reload -> exit 0, healthy=True, no alerts key, empty stderr.
            rc_ok, out_ok, err_ok = self._run_reload(root, ["reload", "quickshell", "--json"])
            self.assertEqual(rc_ok, 0, err_ok)
            parsed_ok = json.loads(out_ok)
            self.assertTrue(parsed_ok["healthy"])
            self.assertNotIn("alerts", parsed_ok)
            self.assertEqual(err_ok, "")

            # Quickshell reload that emits a new errors.jsonl entry -> exit 1 + alerts + stderr.
            def restart_emits_error(argv, **_kw):
                if argv[:3] == ["systemctl", "--user", "restart"]:
                    ev = {"fingerprint": "qs1", "source": "quickshell", "severity": "error", "location": "Panel.qml:9", "message": "ReferenceError: bad"}
                    with log_path.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps(ev) + "\n")
                return self._cp(argv)

            rc_bad, out_bad, err_bad = self._run_reload(root, ["reload", "quickshell", "--json"], run_fn=restart_emits_error)
            self.assertEqual(rc_bad, 1)
            parsed_bad = json.loads(out_bad)
            self.assertFalse(parsed_bad["healthy"])
            self.assertEqual(parsed_bad["alerts"][0]["location"], "Panel.qml:9")
            self.assertIn("alert:", err_bad)
            self.assertIn("Panel.qml:9", err_bad)

            # Quickshell reload ignores unrelated pre-existing Hyprland config errors.
            rc_qs_iso, out_qs_iso, _ = self._run_reload(
                root,
                ["reload", "quickshell", "--json"],
                socket_path=root / "sock",
                socket_query="Config error: unrelated\n",
            )
            self.assertEqual(rc_qs_iso, 0)
            self.assertTrue(json.loads(out_qs_iso)["healthy"])

            # Hyprland reload with active configerror -> exit 1 in human mode + alert on stderr.
            def hypr_cfg_err(argv, **_kw):
                if len(argv) >= 2 and argv[1] == "configerrors":
                    return self._cp(argv, stdout=b"Config error in hyprland.lua: bad option\n")
                return self._cp(argv)

            rc_h, _, err_h = self._run_reload(root, ["--color=never", "reload", "hyprland"], run_fn=hypr_cfg_err)
            self.assertEqual(rc_h, 1)
            self.assertIn("alert:", err_h)
            self.assertIn("bad option", err_h)

    def test_cli_mutating_command_surfaces_new_alerts_in_stderr_and_json(self):
        with tempfile.TemporaryDirectory(prefix="test-hal-cli-alert-") as td:
            log_path = self._make_shell_debug_log(Path(td))

            def panel_with_error(_action, _name, _mode):
                ev = {"fingerprint": "p1", "source": "quickshell", "severity": "error", "location": "Launcher.qml:22", "message": "TypeError: null"}
                with log_path.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(ev) + "\n")
                return {"active": "launcher"}

            with mock.patch.object(self.ipc, "state_dir", return_value=Path(td)), \
                 mock.patch.object(self.ipc, "hypr_socket_query", return_value=None), \
                 mock.patch.object(self.cli, "ALERT_SETTLE_SEC", 0), \
                 mock.patch.object(self.shell, "op_panel", side_effect=panel_with_error):
                rc, out, err = self._run_cli(["--color=never", "--json", "panel", "open", "launcher"])
            self.assertEqual(rc, 0)
            payload = json.loads(out)
            self.assertEqual(payload["active"], "launcher")
            self.assertEqual(payload["alerts"][0]["location"], "Launcher.qml:22")
            self.assertIn("alert:", err)
            self.assertIn("Launcher.qml:22", err)

    def test_sandbox_health_scans_sandbox_quickshell_log_instead_of_host_journal(self):
        from hal import sandbox

        with tempfile.TemporaryDirectory(prefix="test-hal-sandbox-logs-") as td:
            root = Path(td)
            log_dir = root / "logs"
            log_dir.mkdir()
            (log_dir / "quickshell.log").write_text(
                "  INFO: Configuration Loaded\n"
                "  WARN scene: @shell.qml[77:3]: Unable to assign [undefined] to int\n",
                encoding="utf-8",
            )
            with mock.patch.dict(os.environ, {"HAL_SANDBOX_LOG_DIR": str(log_dir)}):
                _, rt = self.health._collect_runtime_errors()
            self.assertEqual(rt["source"], "sandbox")
            self.assertEqual(rt["warnings"], 1)
            self.assertEqual(rt["recent"][0]["location"], "shell.qml:77")

            fake_state = sandbox.SandboxState(
                hyprland_pid=999999, quickshell_pid=None, dbus_pid=None,
                wayland_display="", hyprland_signature="", runtime_dir="", root=str(root),
                repo="", monitors=[], started_at=0.0, env={},
            )
            with mock.patch.object(self.ipc, "runtime_dir", return_value=root), \
                 mock.patch.object(sandbox, "read_state", return_value=fake_state), \
                 mock.patch.object(sandbox, "_is_state_live", return_value=False), \
                 mock.patch.object(sandbox, "_cleanup_state"):
                stopped = sandbox._stop_sandbox()
            self.assertEqual(len(stopped.get("alerts", [])), 1)
            self.assertEqual(stopped["alerts"][0]["location"], "shell.qml:77")

    def test_debug_visualize_toggles_transient_dropin_and_reloads(self):
        with tempfile.TemporaryDirectory(prefix="test-hal-vis-") as td:
            rt = Path(td)
            dropin = rt / "systemd/user/quickshell.service.d/90-visualize.conf"
            ran: list[list[str]] = []
            reloads: list[str] = []

            def fake_run(argv, **_kw):
                ran.append(list(argv))
                return self._cp(argv)

            with (
                mock.patch.object(self.ipc, "runtime_dir", return_value=rt),
                mock.patch.object(self.ipc, "state_dir", return_value=rt),
                mock.patch.object(self.ipc, "run", side_effect=fake_run),
                mock.patch.object(self.health, "_watcher_active", return_value=False),
                mock.patch.object(self.health, "op_reload", side_effect=lambda t: reloads.append(t) or {"reloaded": [t], "healthy": True}),
                mock.patch.dict(os.environ, {"HAL_SANDBOX": ""}, clear=False),
            ):
                rc, out, _ = self._run_cli(["--json", "debug", "visualize"])
                self.assertEqual((rc, json.loads(out)["mode"], json.loads(out)["dropIn"]), (0, "off", None))
                self.assertEqual(ran, [])

                rc, out, _ = self._run_cli(["--json", "debug", "visualize", "changes"])
                self.assertEqual(rc, 0)
                data = json.loads(out)
                self.assertEqual((data["mode"], data["dropIn"], data["healthy"]), ("changes", str(dropin), True))
                self.assertEqual(dropin.read_text(encoding="utf-8"), "[Service]\nEnvironment=QSG_VISUALIZE=changes\n")
                self.assertEqual(ran[-1], ["systemctl", "--user", "daemon-reload"])
                self.assertEqual(reloads, ["quickshell"])

                rc_st, out_st, _ = self._run_cli(["--json", "debug", "status"])
                self.assertEqual((rc_st, json.loads(out_st)["visualize"]), (0, "changes"))

                rc_off, out_off, _ = self._run_cli(["--json", "debug", "visualize", "off"])
                self.assertEqual(rc_off, 0)
                self.assertEqual(json.loads(out_off)["mode"], "off")
                self.assertFalse(dropin.exists())
                self.assertFalse(dropin.parent.exists())
                self.assertEqual(reloads, ["quickshell", "quickshell"])

                rc_bad, _, _ = self._run_cli(["--color=never", "debug", "visualize", "bogus"])
                self.assertEqual(rc_bad, 2)

            with mock.patch.object(self.ipc, "runtime_dir", return_value=rt), mock.patch.dict(os.environ, {"HAL_SANDBOX": "1"}):
                rc_sb, _, err_sb = self._run_cli(["--color=never", "debug", "visualize", "batches"])
            self.assertEqual(rc_sb, 2)
            self.assertIn("--visualize", err_sb)

    def test_bench_anim_panels_mode_measures_real_panels_and_cleans_up(self):
        bench = load_module("bench_anim_427", LIBEXEC_DIR / "bench-anim")
        self.assertEqual(bench._parse_panels("actions, launcher, actions"), ["actions", "launcher"])
        with self.assertRaises(ValueError):
            bench._parse_panels("bogus")
        with self.assertRaises(ValueError):
            bench._parse_panels(" , ")

        calls: list[list[str]] = []
        samples = iter([
            {"deltas": [14.0, 14.2, 16.5], "firstFrameMs": 12.4},
            {"deltas": [14.1, 14.3, 14.0], "firstFrameMs": 8.2},
            {"deltas": [14.0, 22.5, 14.2], "firstFrameMs": 18.0},
            {"deltas": [14.1, 14.0, 14.4], "firstFrameMs": 9.1},
        ])

        def fake_subproc(argv, **_kw):
            calls.append(list(argv))
            if argv[:4] == ["qs", "ipc", "call", "hal"]:
                op = argv[5]
                if op == "status":
                    return subprocess.CompletedProcess(argv, 0, stdout=json.dumps({"ok": True, "data": {"active": "", "windowsShown": 0}}), stderr="")
                if op == "bench" and argv[6] == "sample":
                    return subprocess.CompletedProcess(argv, 0, stdout=json.dumps({"ok": True, "data": next(samples)}), stderr="")
                return subprocess.CompletedProcess(argv, 0, stdout=json.dumps({"ok": True, "data": {"running": op == "start"}}), stderr="")
            return subprocess.CompletedProcess(argv, 0, stdout=json.dumps({"active": ""}), stderr="")

        mons = [{"name": "DP-2", "refreshRate": 70.0, "focused": True}]
        buf = io.StringIO()
        with (
            mock.patch.object(bench, "_monitors", return_value=mons),
            mock.patch.object(bench.subprocess, "run", side_effect=fake_subproc),
            mock.patch.object(bench.time, "sleep"),
            mock.patch.object(bench.sys, "argv", ["bench-anim", "--panels", "actions,look", "--json"]),
            contextlib.redirect_stdout(buf),
        ):
            rc = bench.main()
        payload = json.loads(buf.getvalue())
        self.assertEqual(rc, 1)  # look p95=22.5 > 18.9 budget
        self.assertEqual(payload["mode"], "panels")
        self.assertEqual([r["panel"] for r in payload["results"]], ["actions", "look"])
        self.assertEqual((payload["results"][0]["openMs"], payload["results"][0]["closeMs"], payload["results"][0]["ok"]), (12.4, 8.2, True))
        self.assertEqual((payload["results"][1]["maxMs"], payload["results"][1]["ok"]), (22.5, False))
        self.assertTrue(any(c[-3:] == ["bench", "start", ""] for c in calls))
        self.assertTrue(any(c[-3:] == ["bench", "stop", ""] for c in calls))

        # Invalid panel name fails loudly with exit 2.
        err_buf = io.StringIO()
        with (
            mock.patch.object(bench, "_monitors", return_value=mons),
            mock.patch.object(bench.sys, "argv", ["bench-anim", "--panels", "nope"]),
            contextlib.redirect_stderr(err_buf),
        ):
            self.assertEqual(bench.main(), 2)
        self.assertIn("invalid panel", err_buf.getvalue())



class Hal286RegressionTests(unittest.TestCase):
    def test_shell_debug_selector_handles_split_utf8_and_blocking_io(self):
        import codecs
        import selectors

        sd = load_module("shell_debug_286", LIBEXEC_DIR / "shell-debug")
        r_fd, w_fd = os.pipe()
        os.set_blocking(r_fd, False)
        r_file = os.fdopen(r_fd, "rb", buffering=0)
        sel = selectors.DefaultSelector()
        sel.register(r_file, selectors.EVENT_READ, data="quickshell")
        buffers = {"quickshell": ""}
        decoders = {"quickshell": codecs.getincrementaldecoder("utf-8")("replace")}
        try:
            # Split multi-byte UTF-8 ("é" = b"\xc3\xa9") + invalid byte b"\xff" across reads.
            os.write(w_fd, b"err \xc3")
            self.assertEqual(list(sd._read_selector_lines(sel, buffers, 0.1, decoders)), [])
            os.write(w_fd, b"\xa9 \xff\n")
            lines = list(sd._read_selector_lines(sel, buffers, 0.1, decoders))
            self.assertEqual(lines, [("quickshell", "err é \ufffd")])
            # BlockingIOError must not unregister the stream.
            with (
                mock.patch.object(sd.os, "read", side_effect=BlockingIOError),
                mock.patch.object(sel, "select", return_value=[(sel.get_key(r_file), selectors.EVENT_READ)]),
            ):
                self.assertEqual(list(sd._read_selector_lines(sel, buffers, 0.0, decoders)), [])
            self.assertIn(r_file.fileno(), sel.get_map())
        finally:
            os.close(w_fd)
            sel.close()
            r_file.close()

    def test_cli_window_move_braces_network_bluetooth_vpn_and_completions(self):
        from hal import cli, hypr, ipc, system
        from hal import help as hal_help

        dispatched: list[str] = []
        with (
            mock.patch.object(hypr, "_resolve_window_address", return_value="address:0x123"),
            mock.patch.object(ipc, "hypr_dispatch", side_effect=dispatched.append),
        ):
            res = hypr.op_window("move", "ws{bar}", "0x123")
        self.assertEqual(res["workspace"], "ws{bar}")
        self.assertIn("ws{bar}", dispatched[0])

        calls: list[tuple] = []
        with mock.patch.object(ipc, "qs_hal", side_effect=lambda *a, **kw: calls.append(a) or {"items": []}):
            rc = cli.main(["network", "bluetooth", "toggle"])
            self.assertEqual(rc, 0)
            self.assertEqual(calls[-1], ("net", "bluetooth", "toggle", ""))
            hal_help.complete_topic("settings")
            self.assertEqual(calls[-1], ("prefs", "list", "", ""))
            hal_help.complete_topic("apps")
            self.assertEqual(calls[-1], ("apps", "list", ""))

        ran: list[list[str]] = []
        fake_proc = mock.Mock(stdout=b'{"vpns":[]}')
        with mock.patch.object(ipc, "run", side_effect=lambda argv, **_kw: ran.append(argv) or fake_proc):
            system.op_network("vpn", "up", "work-vpn")
            self.assertEqual(ran[-1][-3:], ["vpn", "up", "work-vpn"])
        with mock.patch.object(ipc, "run_json", side_effect=lambda argv, **_kw: ran.append(argv) or {"vpns": []}):
            system.op_network("vpn", "status", "")
            self.assertEqual(ran[-1][-1], "status")

    def test_default_apps_duplicate_keys_and_apply_ui_toml_rollback(self):
        da = load_module("default_apps_286", LIBEXEC_DIR / "default-apps")
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "mimeapps.list"
            p.write_text("[Default Applications]\ntext/plain=a.desktop\ntext/plain=b.desktop\n", encoding="utf-8")
            da.update_mimeapps_file(p, ["text/plain"], "nvim.desktop")
            self.assertIn("text/plain=nvim.desktop", p.read_text(encoding="utf-8"))

    def test_agents_attention_queue_lifecycle_sorting_and_cli(self):
        from hal import agents, cli

        with tempfile.TemporaryDirectory(prefix="test-agents-") as td, mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": td}):
            empty = agents.op_agents("status")
            self.assertEqual((empty["total"], empty["label"]), (0, ""))

            agents.op_agents("set", "claude-1", "working", "Refactoring auth", name="Claude · api", target="ghostty")
            agents.op_agents("set", "codex-2", "needs-you", "Approve migration?", name="Codex · db", target="0xdeadbeef")
            snap = agents.op_agents("set", "t3-3", "done", "Opened PR #180", name="T3 · hal")
            self.assertEqual((snap["working"], snap["needsYou"], snap["done"]), (1, 1, 1))
            self.assertEqual(snap["label"], "1 working · 1 needs you")
            # Needs-you must sort first, then working, then done.
            self.assertEqual([i["id"] for i in snap["items"]], ["codex-2", "claude-1", "t3-3"])

            # Clearing done keeps active agents.
            after_clear = agents.op_agents("clear", "done")
            self.assertEqual([i["id"] for i in after_clear["items"]], ["codex-2", "claude-1"])

            # CLI set with --name and --target works end-to-end.
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = cli.main(["agents", "set", "opencode-4", "working", "Running", "tests", "--name", "OpenCode", "--target", "kitty", "--json"])
            self.assertEqual(rc, 0)
            cli_res = json.loads(buf.getvalue())
            self.assertEqual(cli_res["working"], 2)
            self.assertEqual(cli_res["label"], "2 working · 1 needs you")

            with self.assertRaises(agents.HalError):
                agents.op_agents("set", "bad-1", "bogus")

            agents.op_agents("remove", "codex-2")
            self.assertEqual(agents.op_agents("status")["needsYou"], 0)
            self.assertEqual(agents.op_agents("clear", "all")["total"], 0)

    def test_focus_block_domain_normalization_apply_and_clean_restore(self):
        fb = load_module("focus_block_309", LIBEXEC_DIR / "focus-block")
        self.assertEqual(
            fb.normalize_domains("https://www.youtube.com/watch?v=1, reddit.com, bad domain, x.com, youtube.com"),
            ["youtube.com", "reddit.com", "x.com"],
        )
        with tempfile.TemporaryDirectory(prefix="test-focus-block-") as td:
            hosts = Path(td) / "hosts"
            original = "127.0.0.1 localhost\n::1 localhost\n"
            hosts.write_text(original, encoding="utf-8")
            with mock.patch.dict(os.environ, {"HAL_HOSTS_FILE": str(hosts)}):
                applied = fb.apply_domains("youtube.com, reddit.com")
                self.assertTrue(applied["ok"])
                self.assertEqual(applied["domains"], ["youtube.com", "reddit.com"])
                body = hosts.read_text(encoding="utf-8")
                self.assertIn("0.0.0.0 youtube.com www.youtube.com", body)
                self.assertIn("127.0.0.1 localhost", body)
                self.assertEqual(fb.status()["domains"], ["youtube.com", "reddit.com"])

                # Partial unblock (5-min escape hatch for youtube.com) keeps reddit.com blocked.
                partial = fb.apply_domains("reddit.com")
                self.assertEqual(partial["domains"], ["reddit.com"])
                self.assertNotIn("youtube.com", hosts.read_text(encoding="utf-8"))

                # Clear restores original hosts content verbatim.
                cleared = fb.apply_domains("")
                self.assertTrue(cleared["ok"])
                self.assertEqual(hosts.read_text(encoding="utf-8"), original)

    def test_removed_cloud_command_fails_loudly(self):
        from hal import cli

        buf = io.StringIO()
        with contextlib.redirect_stderr(buf):
            rc = cli.main(["--color=never", "cloud"])
        self.assertEqual(rc, 2)
        self.assertIn("unknown command 'cloud'", buf.getvalue())

    def test_default_apps_launch_prefers_xdg_default(self):
        da = load_module("default_apps_launch", LIBEXEC_DIR / "default-apps")
        with (
            mock.patch.object(da.shutil, "which", return_value="/usr/bin/gtk-launch"),
            mock.patch.object(da.os, "execvp") as execvp,
        ):
            da.launch_role("browser", "ardia", query_fn=lambda _m: "brave-browser.desktop")
        execvp.assert_called_once_with("gtk-launch", ["gtk-launch", "brave-browser.desktop"])


class HalFocusAndTimerTests(unittest.TestCase):
    def setUp(self):
        from hal import cli, shell

        self.cli = cli
        self.shell = shell

    def test_focus_goal_and_duration_parsing_and_dispatch(self):
        self.assertEqual(self.shell.parse_duration_prefix("25m Ship PR"), (1500, "Ship PR", True))
        self.assertEqual(self.shell.parse_duration_prefix("1h 30 Roast"), (5400, "Roast", True))
        self.assertEqual(self.shell.parse_duration_prefix("Write docs"), (0, "Write docs", True))
        self.assertEqual(self.shell.parse_duration_prefix("2nd draft"), (0, "2nd draft", True))
        self.assertEqual(self.shell.parse_duration_prefix("15 30")[2], False)
        self.assertEqual(self.shell.parse_duration_prefix("0m")[2], False)

        calls: list[tuple[str, ...]] = []

        def fake_qs(*args, **_kw):
            calls.append(tuple(args))
            return {"focus": True, "focusGoal": "Ship PR"}

        with mock.patch("hal.ipc.qs_hal", side_effect=fake_qs), mock.patch("hal.health.collect_alerts", return_value=[]):
            self.assertEqual(self.cli.main(["focus", "25m", "Ship", "PR"]), 0)
            self.assertEqual(self.cli.main(["focus", "Write", "docs"]), 0)
            self.assertEqual(self.cli.main(["focus", "--goal", "Deep work"]), 0)
            self.assertEqual(self.cli.main(["focus", "goal", "clear"]), 0)
            self.assertNotEqual(self.cli.main(["now", "status"]), 0)

        self.assertEqual(
            calls,
            [
                ("mode", "focus", "on", "25\tShip PR"),
                ("mode", "focus", "on", "0\tWrite docs"),
                ("mode", "focus", "on", "0\tDeep work"),
                ("mode", "focus", "goal", ""),
            ],
        )

    def test_timer_optional_name_parsing_dispatch_and_status(self):
        ran: list[list[str]] = []

        def fake_run(argv, **_kw):
            ran.append(list(argv))
            return mock.Mock(returncode=0, stdout=b"", stderr=b"")

        with tempfile.TemporaryDirectory(prefix="test-hal-timer-") as td:
            rt = Path(td)
            (rt / "timer").write_text("1000 1600\nSteep tea\n", encoding="utf-8")
            with (
                mock.patch("hal.ipc.run", side_effect=fake_run),
                mock.patch("hal.ipc.runtime_dir", return_value=rt),
                mock.patch("hal.ipc.qs_hal", return_value={"timerActive": True, "timerLeft": 420, "timerName": "Steep tea"}),
                mock.patch("hal.health.collect_alerts", return_value=[]),
            ):
                self.assertEqual(self.cli.main(["timer", "10m", "Pasta", "sauce"]), 0)
                self.assertEqual(self.cli.main(["timer", "90s", "--name", "Steep tea"]), 0)
                self.assertEqual(self.cli.main(["timer", "25"]), 0)
                status = self.shell.op_timer("status")

        self.assertEqual(ran[0][-3:], ["600s", "--name", "Pasta sauce"])
        self.assertEqual(ran[1][-3:], ["90s", "--name", "Steep tea"])
        self.assertEqual(ran[2][-1:], ["1500s"])
        self.assertEqual(status["name"], "Steep tea")
        self.assertTrue(status["active"])


