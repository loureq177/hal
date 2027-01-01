import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

from _common import HAL_LIB_DIR, LIBEXEC_DIR, REPO, _mcp_python, load_module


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

    def test_cli_flags_route_inline_and_spaced_options_to_capture(self):
        with mock.patch.object(self.system, "op_capture", return_value={"text": "ok"}) as cap:
            rc, out, _ = self._run_cli(
                ["--json", "capture", "ocr", "--geom", "0,0 100x50", "--lang=pol+eng", "--clipboard"]
            )
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out), {"text": "ok"})
        cap.assert_called_once_with(
            "ocr",
            geom="0,0 100x50",
            monitor=None,
            window=None,
            output=None,
            lang="pol+eng",
            to_clipboard=True,
        )

    def _run_cli(self, argv: list[str]) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = self.cli.main(argv)
        return rc, out.getvalue(), err.getvalue()

    def test_cli_public_contract_help_completions_aliases_and_json_errors(self):
        rc, out, _ = self._run_cli(["--help"])
        self.assertEqual(rc, 0)
        self.assertIn("Usage: hal [OPTIONS] <COMMAND>", out)
        self.assertIn("Common:", out)

        for argv, expected in (
            (["help", "lock"], "Usage: hal power"),
            (["--help", "lock"], "Usage: hal power"),
            (["help", "theme"], "Usage: hal look"),
            (["help", "accent"], "Usage: hal look"),
            (["help", "battery-care"], "Usage: hal mode"),
            (["help", "record"], "Usage: hal mode"),
            (["help", "audio"], "Aliases: a"),
            (["help", "update"], "Usage: hal update"),
            (["help", "cleanup"], "Usage: hal cleanup"),
            (["help", "clean"], "Usage: hal cleanup"),
            (["help", "screenshot"], "libexec/hal/screenshot"),
            (["help", "help"], "Common:"),
        ):
            rc, out, _ = self._run_cli(argv)
            self.assertEqual(rc, 0, argv)
            self.assertIn(expected, out)

        # Committed zsh completion stays in sync with `hal completions zsh` and covers every command.
        rc, comp_out, _ = self._run_cli(["completions", "zsh"])
        self.assertEqual(rc, 0)
        self.assertEqual((REPO / "home/.local/share/zsh/completions/_hal").read_text(), comp_out)
        rc, listed, _ = self._run_cli(["_complete", "commands"])
        self.assertEqual(rc, 0)
        cmd_names = {ln.split(":", 1)[0] for ln in listed.splitlines() if ln.strip()}
        self.assertTrue({"window", "workspace", "panel", "mode", "audio", "mcp", "update", "cleanup", "theme", "accent", "lock", "help"} <= cmd_names)
        for name in cmd_names:
            self.assertIn(f"    '{name}:", comp_out)

        # Missing option value fails loudly with code 2.
        rc, _, err = self._run_cli(["--color=never", "capture", "region", "--geom"])
        self.assertEqual(rc, 2)
        self.assertIn("--geom", err)

        # Unknown command gives structured JSON error under --json and typo suggestion in plain mode.
        rc, out, _ = self._run_cli(["--json", "windwo"])
        self.assertEqual(rc, 2)
        self.assertEqual(json.loads(out)["ok"], False)
        rc, _, err = self._run_cli(["--color=never", "windwo"])
        self.assertEqual(rc, 2)
        self.assertIn("window", err)

    def test_cli_state_health_and_aliases_through_main(self):
        fake_mon = {"name": "eDP-1", "x": 0, "y": 0, "width": 1920, "height": 1080, "scale": 1, "transform": 0, "focused": True, "dpmsStatus": True, "activeWorkspace": {"name": "1"}}
        with mock.patch.object(self.ipc, "hypr_json", side_effect=lambda c, **_kw: [fake_mon] if c == "monitors" else []), \
             mock.patch.object(self.ipc, "qs_hal", return_value={"panel": "none"}):
            rc, out, _ = self._run_cli(["state", "--json"])
            self.assertEqual(rc, 0)
            self.assertEqual(json.loads(out)["hyprland"]["monitors"][0]["name"], "eDP-1")
            rc_alias, out_alias, _ = self._run_cli(["w", "list", "--json"])
            self.assertEqual(rc_alias, 0)
            self.assertEqual(json.loads(out_alias), [])

        with mock.patch.object(self.health, "op_health", return_value={"healthy": True, "issues": []}):
            rc, out, _ = self._run_cli(["health", "--json"])
            self.assertEqual(rc, 0)
            self.assertTrue(json.loads(out)["healthy"])
        with mock.patch.object(self.health, "op_health", return_value={"healthy": False, "issues": ["quickshell hal IPC unavailable"]}):
            rc, out, _ = self._run_cli(["health", "--json"])
            self.assertEqual(rc, 1)
            self.assertFalse(json.loads(out)["healthy"])

    def test_cli_shorthands_theme_accent_and_focus_duration(self):
        look_calls: list[tuple[str, str]] = []
        ipc_calls: list[tuple[Any, ...]] = []
        with mock.patch.object(self.shell, "op_look", side_effect=lambda a, v="": (look_calls.append((a, v)), {"ok": True})[1]), \
             mock.patch.object(self.ipc, "qs_hal", side_effect=lambda *args, **_kw: (ipc_calls.append(args), {"focus": True})[1]):
            for argv in (["theme"], ["theme", "catppuccin"], ["accent", "reset"], ["focus", "25m"], ["focus", "1h", "30"]):
                rc, _, err = self._run_cli(argv)
                self.assertEqual(rc, 0, (argv, err))
        self.assertEqual(look_calls, [("themes", ""), ("theme", "catppuccin"), ("accent", "reset")])
        self.assertEqual(ipc_calls, [("mode", "focus", "on", "25"), ("mode", "focus", "on", "90")])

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

    def test_fastmcp_server_instructions_schemas_annotations_and_dispatch(self):
        mcp_py = _mcp_python(self)
        probe = r"""
import asyncio, contextlib, json, sys
from unittest import mock

sys.path.insert(0, sys.argv[1])
from fastmcp.exceptions import ToolError
from hal import health, mcp_server, shell, system

srv = mcp_server.create_server()
assert srv.instructions and "hal_health" in srv.instructions and "confirm=true" in srv.instructions

async def run():
    tools = await srv.list_tools()
    by_name = {t.name: t for t in tools}
    expected = {"hal_state", "hal_health", "hal_window", "hal_workspace", "hal_panel", "hal_mode", "hal_now", "hal_audio", "hal_notifications", "hal_system", "hal_power", "hal_capture"}
    assert set(by_name) == expected, sorted(by_name)
    assert by_name["hal_health"].annotations.readOnlyHint is True
    assert by_name["hal_system"].annotations.destructiveHint is False
    assert by_name["hal_power"].annotations.destructiveHint is True
    sys_sub = by_name["hal_system"].parameters["properties"]["subsystem"]["enum"]
    assert "eval" not in sys_sub and "power" not in sys_sub
    assert "eval" not in (by_name["hal_system"].description or "").lower()

    resources = await srv.list_resources()
    assert {str(r.uri) for r in resources} == {"hal://state", "hal://health"}

    with mock.patch.object(health, "op_state", return_value={"shell": {"panel": "none"}}), \
         mock.patch.object(health, "op_health", return_value={"healthy": True, "issues": [], "runtimeErrors": {"source": "daemon", "errors": 0}}), \
         mock.patch.object(shell, "op_panel", return_value={"active": "none"}):
        res_state = await srv.read_resource("hal://state")
        assert json.loads(res_state.contents[0].content)["shell"]["panel"] == "none"
        res_health = await srv.call_tool("hal_health", {})
        assert json.loads(res_health.content[0].text)["healthy"] is True
        res_panel = await srv.call_tool("hal_panel", {"action": "status"})
        assert json.loads(res_panel.content[0].text)["active"] == "none"

        # Destructive poweroff without confirm=True must raise ToolError with HAL quote.
        try:
            await srv.call_tool("hal_power", {"action": "poweroff"})
            raise AssertionError("expected ToolError for unconfirmed poweroff")
        except ToolError as exc:
            assert "I'm sorry" in str(exc)

        # vpn with empty target must fail rather than toggling a vpn named 'status'.
        try:
            await srv.call_tool("hal_system", {"subsystem": "net", "action": "vpn", "target": ""})
            raise AssertionError("expected ToolError for missing vpn id")
        except ToolError as exc:
            assert "vpn id required" in str(exc)

        # Every advertised hal_system subsystem dispatches cleanly.
        with contextlib.ExitStack() as stack:
            for mod, attr in (
                (shell, "op_look"), (system, "op_net"), (shell, "op_prefs"),
                (system, "op_clipboard"), (shell, "op_weather"), (health, "op_debug"),
                (shell, "op_keys"), (shell, "op_cmd"), (shell, "op_app"),
                (system, "op_cloud"), (system, "op_sys"),
            ):
                stack.enter_context(mock.patch.object(mod, attr, return_value={}))
            for sub in sys_sub:
                await srv.call_tool("hal_system", {"subsystem": sub, "action": "status"})

asyncio.run(run())
"""
        proc = subprocess.run([str(mcp_py), "-B", "-c", probe, str(HAL_LIB_DIR)], capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)

    def test_numeric_arg_validation(self):
        with self.assertRaises(self.hal_pkg.HalError) as ctx:
            self.hypr.op_window("resize", "abc", "100")
        self.assertEqual(ctx.exception.code, 2)

        err_buf = io.StringIO()
        with contextlib.redirect_stderr(err_buf):
            rc = self.cli.main(["events", "--count", "abc"])
        self.assertEqual(rc, 2)
        self.assertIn("--count", err_buf.getvalue())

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
            self.assertIn("disabled = true", dispatches[-1])
        with mock.patch.object(self.ipc, "hypr_json", return_value=one), \
             mock.patch.object(self.ipc, "hypr_dispatch", side_effect=dispatches.append):
            with self.assertRaises(self.hal_pkg.HalError):
                self.hypr.op_monitor("disable", "eDP-1")
            res_en = self.hypr.op_monitor("enable", "DP-7")
            self.assertFalse(res_en["disabled"])
            self.assertIn("disabled = false", dispatches[-1])

    def test_op_sys_updates_queries_checkupdates_and_pacdiff(self):
        def fake_run(argv, **_kw):
            if argv == ["checkupdates"]:
                return self._cp(argv, stdout=b"linux 6.12-1 -> 6.12-2\n")
            if argv == ["pacdiff", "-o"]:
                return self._cp(argv, stdout=b"/etc/foo.conf.pacnew\n")
            raise AssertionError(f"unexpected call {argv}")

        with mock.patch.object(self.system.shutil, "which", side_effect=lambda c: f"/usr/bin/{c}"), \
             mock.patch.object(self.ipc, "run", side_effect=fake_run):
            res = self.system.op_sys("updates")
        self.assertEqual(res["count"], 1)
        self.assertEqual(res["pacnew"], 1)
        self.assertEqual(res["packages"], ["linux 6.12-1 -> 6.12-2"])
        self.assertNotIn("lines", res)

    def test_bare_hal_prints_grouped_help_and_fmt_renders_clean_tables(self):
        rc, out, _ = self._run_cli([])
        self.assertEqual(rc, 0)
        self.assertIn("Common:", out)
        self.assertIn("Desktop & Agent Control:", out)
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

    def test_op_net_tailscale_status_reads_without_toggling(self):
        seen: list[list[str]] = []

        def fake_run(argv, **_kw):
            seen.append(argv)
            return self._cp(argv, stdout=b'{"tailscale": {"connected": true}}\n')

        with mock.patch.object(self.ipc, "libexec", return_value="/libexec/network"), \
             mock.patch.object(self.ipc, "run", side_effect=fake_run):
            res = self.system.op_net("tailscale", "status")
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
                    with self.assertRaises(self.hal_pkg.HalError):
                        self.shell.op_audio("media", act, "10" if act == "seek" else "")
                qs_mock.assert_not_called()

                # Read-only status and pause still pass through while locked.
                self.shell.op_media("status")
                self.shell.op_media("pause")
                self.shell.op_audio("media", "pause")
                self.assertEqual(
                    qs_mock.call_args_list,
                    [
                        mock.call("audio", "media", "status", ""),
                        mock.call("audio", "media", "pause", ""),
                        mock.call("audio", "media", "pause", ""),
                    ],
                )

                # Once unlocked, playback actions reach Quickshell IPC normally.
                sentinel.unlink()
                qs_mock.reset_mock()
                self.shell.op_media("play")
                self.shell.op_media("toggle")
                self.shell.op_audio("media", "next")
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

    def test_mcp_stdio_automatically_surfaces_new_alerts_and_omits_when_clean(self):
        mcp_py = _mcp_python(self)
        with tempfile.TemporaryDirectory(prefix="test-hal-mcp-alerts-") as td:
            state_dir = Path(td) / "state"
            # Seed a pre-existing historical error that must NOT fire on the first tool call.
            log_path = self._make_shell_debug_log(
                state_dir,
                [{"fingerprint": "hist", "source": "quickshell", "severity": "error", "location": "Old.qml:1", "message": "historical"}],
            )
            runner = (
                "import sys; from unittest import mock; sys.path.insert(0, sys.argv[1]); "
                "from hal import health, ipc, mcp_server, shell; "
                "mcp_server.ALERT_SETTLE_SEC = 0; "
                "p1 = mock.patch.object(shell, 'op_panel', return_value={'active': 'launcher'}); "
                "p2 = mock.patch.object(ipc, 'hypr_socket_query', return_value=None); "
                "p3 = mock.patch.object(health, 'op_state', return_value={'shell': {}, 'hyprland': {}}); "
                "p1.start(); p2.start(); p3.start(); mcp_server.run_mcp_stdio()"
            )
            env = {**os.environ, "XDG_STATE_HOME": str(state_dir)}
            env.pop("HYPRLAND_INSTANCE_SIGNATURE", None)
            proc = subprocess.Popen(
                [str(mcp_py), "-B", "-c", runner, str(HAL_LIB_DIR)],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=env,
            )
            try:
                stdin, stdout = proc.stdin, proc.stdout
                assert stdin is not None and stdout is not None

                def send(msg: dict) -> None:
                    stdin.write(json.dumps(msg) + "\n")
                    stdin.flush()

                def recv_until_id(req_id: int) -> tuple[dict, list[dict]]:
                    notifs: list[dict] = []
                    while True:
                        line = stdout.readline()
                        assert line, "MCP server exited early"
                        data = json.loads(line)
                        if data.get("id") == req_id:
                            return data, notifs
                        notifs.append(data)

                send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}})
                init_resp, _ = recv_until_id(1)
                self.assertIn("alerts", init_resp["result"]["instructions"])
                send({"jsonrpc": "2.0", "method": "notifications/initialized"})

                # Call 1 (clean): historical error is skipped; no alerts key and no notification.
                send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "hal_panel", "arguments": {"action": "open", "name": "launcher"}}})
                r1, n1 = recv_until_id(2)
                self.assertEqual(json.loads(r1["result"]["content"][0]["text"]), {"active": "launcher"})
                self.assertEqual(n1, [])

                # Call 2: warning alert surfaced on a READ-ONLY tool (`hal_state`) with warning notification!
                warn_ev = {"fingerprint": "live_warn", "source": "quickshell", "severity": "warn", "location": "shell.qml:77", "message": "Unable to assign [undefined] to int"}
                with log_path.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(warn_ev) + "\n")
                send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "hal_state", "arguments": {}}})
                r_warn, n_warn = recv_until_id(3)
                p_warn = json.loads(r_warn["result"]["content"][0]["text"])
                self.assertEqual(len(p_warn["alerts"]), 1)
                self.assertEqual(p_warn["alerts"][0]["severity"], "warning")
                self.assertEqual(p_warn["alerts"][0]["location"], "shell.qml:77")
                self.assertTrue(any(n.get("method") == "notifications/message" and n["params"]["level"] == "warning" for n in n_warn), n_warn)

                # Inject a new live error into errors.jsonl.
                live_ev = {"fingerprint": "live1", "source": "quickshell", "severity": "error", "location": "Bar.qml:77", "message": "TypeError: undefined"}
                with log_path.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(live_ev) + "\n")

                # Call 3: alerts automatically surfaced in tool response AND MCP log notification.
                send({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "hal_panel", "arguments": {"action": "close"}}})
                r2, n2 = recv_until_id(4)
                p2 = json.loads(r2["result"]["content"][0]["text"])
                self.assertEqual(p2["active"], "launcher")
                self.assertEqual(len(p2["alerts"]), 1)
                self.assertEqual(p2["alerts"][0]["location"], "Bar.qml:77")
                self.assertTrue(any(n.get("method") == "notifications/message" and n["params"]["level"] == "error" for n in n2), n2)

                # Call 4 (no new errors): alerts omitted again.
                send({"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "hal_panel", "arguments": {"action": "status"}}})
                r3, n3 = recv_until_id(5)
                self.assertNotIn("alerts", json.loads(r3["result"]["content"][0]["text"]))
                self.assertEqual(n3, [])
            finally:
                for stream in (proc.stdin, proc.stdout, proc.stderr):
                    if stream:
                        stream.close()
                proc.wait(timeout=5)

    def test_agent_hooks_zero_spam_baseline_delta_stop_and_install(self):
        from hal import hooks

        with tempfile.TemporaryDirectory(prefix="test-hal-hooks-") as td:
            root = Path(td)
            state_dir = root / "state"
            sd_dir = state_dir / "shell-debug"
            sd_dir.mkdir(parents=True)
            log_path = sd_dir / "errors.jsonl"
            art_dir = root / "artifacts"

            # Seed pre-existing error + warning before the turn starts.
            old_ev = {"fingerprint": "old", "source": "quickshell", "severity": "error", "location": "Old.qml:1", "message": "old"}
            log_path.write_text(json.dumps(old_ev) + "\n", encoding="utf-8")

            hypr_cfg = "pre-existing config error\n"
            monitors_payload = json.dumps([{"name": "eDP-1", "solitaryBlockedBy": []}])

            def fake_sock(cmd: str, **_kw):
                if cmd == "/configerrors":
                    return hypr_cfg
                if cmd == "j/monitors":
                    return monitors_payload
                return ""

            base_payload = {"conversationId": "conv-1", "artifactDirectoryPath": str(art_dir)}
            with mock.patch.object(self.ipc, "state_dir", return_value=state_dir), mock.patch.object(
                self.ipc, "hypr_socket_query", side_effect=fake_sock
            ):
                # 1. invocationNum=0 sets baseline and stays silent on pre-existing errors.
                res0 = hooks.run_hook(raw_stdin=json.dumps({**base_payload, "hookEventName": "PreInvocation", "invocationNum": 0}))
                self.assertEqual(res0, {})

                # 2. Both warnings and errors trigger one-shot systemMessage injection (never repeated).
                warn_ev = {"fingerprint": "w1", "source": "quickshell", "severity": "warn", "location": "shell.qml:77", "message": "Unable to assign [undefined] to int"}
                with log_path.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(warn_ev) + "\n")
                res1 = hooks.run_hook(raw_stdin=json.dumps({**base_payload, "hookEventName": "PreInvocation", "invocationNum": 1}))
                msg1 = res1["injectSteps"][0]["systemMessage"]["systemMessage"]
                self.assertIn("shell.qml:77", msg1)
                self.assertEqual(
                    hooks.run_hook(raw_stdin=json.dumps({**base_payload, "hookEventName": "PreInvocation", "invocationNum": 1})),
                    {},
                )

                err_ev = {"fingerprint": "e1", "source": "quickshell", "severity": "error", "location": "Bar.qml:99", "message": "ReferenceError: boom"}
                with log_path.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(err_ev) + "\n")
                hypr_cfg = "pre-existing config error\nnew hyprctl dispatch error\n"
                res2 = hooks.run_hook(raw_stdin=json.dumps({**base_payload, "hookEventName": "PreInvocation", "invocationNum": 2}))
                msg2 = res2["injectSteps"][0]["systemMessage"]["systemMessage"]
                self.assertIn("Bar.qml:99", msg2)
                self.assertIn("new hyprctl dispatch error", msg2)
                self.assertNotIn("pre-existing config error", msg2)

                # 3. Same errors are never re-injected on the next invocation (zero duplicate spam).
                self.assertEqual(
                    hooks.run_hook(raw_stdin=json.dumps({**base_payload, "hookEventName": "PreInvocation", "invocationNum": 3})),
                    {},
                )

                # 4. Stop catches late-arriving error once, and never loops when continuationActive=true or canceled.
                late_ev = {"fingerprint": "e2", "source": "hyprland", "severity": "error", "location": "hyprctl:configerrors", "message": "late error"}
                with log_path.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(late_ev) + "\n")
                stop_cancel = hooks.run_hook(raw_stdin=json.dumps({**base_payload, "hookEventName": "Stop", "terminationReason": "USER_CANCELED"}))
                self.assertEqual(stop_cancel, {})
                stop_cont = hooks.run_hook(raw_stdin=json.dumps({**base_payload, "hookEventName": "Stop", "continuationActive": True}))
                self.assertEqual(stop_cont, {})
                stop_hit = hooks.run_hook(raw_stdin=json.dumps({**base_payload, "hookEventName": "Stop", "terminationReason": "NO_TOOL_CALL"}))
                self.assertEqual(stop_hit["decision"], "continue")
                self.assertIn("late error", stop_hit["reason"])
                self.assertEqual(
                    hooks.run_hook(raw_stdin=json.dumps({**base_payload, "hookEventName": "Stop", "terminationReason": "NO_TOOL_CALL"})),
                    {},
                )

                # 5. Active Hyprland CONFIGERROR emergency banner surfaces even at invocationNum=0.
                monitors_payload = json.dumps([{"name": "eDP-1", "solitaryBlockedBy": ["CONFIGERROR"]}])
                res_emerg = hooks.run_hook(raw_stdin=json.dumps({**base_payload, "hookEventName": "PreInvocation", "invocationNum": 0}))
                self.assertIn("CONFIGERROR", res_emerg["injectSteps"][0]["systemMessage"]["systemMessage"])

            # 6. install_hooks preserves existing hooks and symlinks T3 provider dirs idempotently.
            fake_home = root / "home"
            gemini_cfg = fake_home / ".gemini/config"
            gemini_cfg.mkdir(parents=True)
            (gemini_cfg / "hooks.json").write_text(json.dumps({"user-hook": {"enabled": False}}), encoding="utf-8")
            t3_cfg = fake_home / ".t3/userdata/providers/antigravity/abc123/config"
            t3_cfg.mkdir(parents=True)

            installed = hooks.install_hooks(home=fake_home)
            self.assertTrue(installed["ok"])
            merged = json.loads((gemini_cfg / "hooks.json").read_text(encoding="utf-8"))
            self.assertIn("user-hook", merged)
            self.assertEqual(merged["hal-health"]["PreInvocation"][0]["command"], "hal hook")
            self.assertTrue((t3_cfg / "hooks.json").is_symlink())
            self.assertEqual((t3_cfg / "hooks.json").resolve(), (gemini_cfg / "hooks.json").resolve())
            # Idempotent second install.
            self.assertTrue(hooks.install_hooks(home=fake_home)["ok"])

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
                hyprland_pid=999999, quickshell_pid=None, dbus_pid=None, peek_pid=None,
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

    def test_cli_window_move_braces_bluetooth_alias_vpn_and_completions(self):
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
            rc = cli.main(["bluetooth", "toggle"])
            self.assertEqual(rc, 0)
            self.assertEqual(calls[-1], ("net", "bt", "toggle", ""))
            hal_help.complete_topic("launcher-cmds")
            self.assertEqual(calls[-1], ("commands", "list", ""))
            hal_help.complete_topic("apps")
            self.assertEqual(calls[-1], ("apps", "list", ""))

        ran: list[list[str]] = []
        fake_proc = mock.Mock(stdout=b'{"vpns":[]}')
        with mock.patch.object(ipc, "run", side_effect=lambda argv, **_kw: ran.append(argv) or fake_proc):
            system.op_net("vpn", "up", "work-vpn")
            self.assertEqual(ran[-1][-3:], ["vpn", "up", "work-vpn"])
        with mock.patch.object(ipc, "run_json", side_effect=lambda argv, **_kw: ran.append(argv) or {"vpns": []}):
            system.op_net("vpn", "status", "")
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

    def test_op_cloud_list_string_and_client_passthrough(self):
        from hal import ipc, system

        with mock.patch.object(ipc, "run", return_value=subprocess.CompletedProcess([], 0, b"gdrive\nonedrive\n", b"")):
            res = system.op_cloud("list")
        self.assertEqual(res["mounts"], ["gdrive", "onedrive"])
        self.assertEqual(res["output"], "gdrive\nonedrive")
        with (
            mock.patch.object(sys.stdin, "isatty", return_value=True),
            mock.patch.object(sys.stdout, "isatty", return_value=True),
            mock.patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as sp_run,
        ):
            res = system.op_cloud("add", "gdrive")
        self.assertTrue(res["ok"])
        self.assertEqual(sp_run.call_args.args[0][-2:], ["add", "gdrive"])
        with (
            mock.patch.object(sys.stdin, "isatty", return_value=True),
            mock.patch.object(sys.stdout, "isatty", return_value=True),
            mock.patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as sp_run,
        ):
            res = system.op_cloud("client", "gdrive")
        self.assertEqual(res["action"], "client")
        self.assertEqual(sp_run.call_args.args[0][-2:], ["client", "gdrive"])

    def test_default_apps_launch_prefers_xdg_default(self):
        da = load_module("default_apps_launch", LIBEXEC_DIR / "default-apps")
        with (
            mock.patch.object(da.shutil, "which", return_value="/usr/bin/gtk-launch"),
            mock.patch.object(da.os, "execvp") as execvp,
        ):
            da.launch_role("browser", "ardia", query_fn=lambda _m: "brave-browser.desktop")
        execvp.assert_called_once_with("gtk-launch", ["gtk-launch", "brave-browser.desktop"])


class HalNowTests(unittest.TestCase):
    def setUp(self):
        from hal import cli, now

        self.cli = cli
        self.now = now
        self.td = tempfile.TemporaryDirectory(prefix="test-hal-now-")
        self.addCleanup(self.td.cleanup)
        self.env = {
            "XDG_STATE_HOME": str(Path(self.td.name) / "state"),
            "XDG_CONFIG_HOME": str(Path(self.td.name) / "cfg"),
            "HAL_NOW_NO_SYNC": "1",
        }

    def test_now_queue_done_rollover_and_cli_shorthand(self):
        with mock.patch.dict(os.environ, self.env):
            s = self.now.op_now("set", "Fix login bug")
            self.assertEqual(s["now"], "Fix login bug")
            self.assertEqual(s["doneToday"], 0)
            self.now.op_now("add", "Pay bills")
            self.now.op_now("add", "Review PR")
            s = self.now.op_now("next", "2")
            self.assertEqual(s["now"], "Review PR")
            self.assertEqual(s["next"], ["Fix login bug", "Pay bills"])
            s = self.now.op_now("done", promote_next=True)
            self.assertEqual(s["completed"], "Review PR")
            self.assertEqual(s["doneToday"], 1)
            self.assertEqual(s["now"], "Fix login bug")
            self.assertEqual(s["next"], ["Pay bills"])
            s = self.now.op_now("drop", "1")
            self.assertEqual(s["dropped"], "Pay bills")
            self.assertEqual(s["next"], [])
            # Daily rollover resets doneToday when doneDate is from a previous day.
            raw = json.loads(self.now.state_path().read_text(encoding="utf-8"))
            raw["doneDate"] = "2000-01-01"
            self.now.state_path().write_text(json.dumps(raw), encoding="utf-8")
            self.assertEqual(self.now.op_now("status")["doneToday"], 0)
            # CLI shorthand `hal now <free text>` sets current goal.
            rc = self.cli.main(["now", "Ship", "HAL-307"])
            self.assertEqual(rc, 0)
            self.assertEqual(self.now.op_now("status")["now"], "Ship HAL-307")

    def test_now_pluggable_hooks_set_done_and_pull(self):
        import time

        hdir = Path(self.env["XDG_CONFIG_HOME"]) / "hal/now-hooks"
        hdir.mkdir(parents=True, exist_ok=True)
        log_file = Path(self.td.name) / "events.log"
        for name in ("on-set", "on-done"):
            p = hdir / name
            p.write_text(f'#!/usr/bin/env sh\nprintf "%s:%s\\n" "$HAL_NOW_EVENT" "$HAL_NOW_TEXT" >> "{log_file}"\n', encoding="utf-8")
            p.chmod(0o755)
        pull = hdir / "pull"
        pull.write_text('#!/usr/bin/env sh\nprintf \'{"now":"Pulled task","next":["Chore A","Chore B"]}\\n\'\n', encoding="utf-8")
        pull.chmod(0o755)

        with mock.patch.dict(os.environ, self.env):
            res = self.now.op_now("pull")
            self.assertEqual(res["now"], "Pulled task")
            self.assertEqual(res["next"], ["Chore A", "Chore B"])
            self.assertEqual(res["hooks"], ["on-set", "on-done", "pull"])
            self.now.op_now("done", promote_next=True)
            for _ in range(40):
                if log_file.is_file() and len(log_file.read_text(encoding="utf-8").splitlines()) >= 2:
                    break
                time.sleep(0.05)
            lines = log_file.read_text(encoding="utf-8").splitlines()
            self.assertIn("done:Pulled task", lines)
            self.assertIn("set:Chore A", lines)


