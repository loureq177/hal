import array
import dataclasses
import io
import json
import math
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from _common import LIB_DIR, REPO, load_module


class TestAgentSandbox(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        import hal.cli as cli_mod
        import hal.sandbox as sandbox_mod

        cls.cli = cli_mod
        cls.sb = sandbox_mod

    def _seed_sandbox(self, theme: str, *, ui_rc: int = 0, ui_err: str = ""):
        td = tempfile.TemporaryDirectory(prefix="test-sb-seed-")
        self.addCleanup(td.cleanup)
        paths = self.sb._make_paths(Path(td.name))
        calls: list[list[str]] = []

        def fake_run(argv, **_kw):
            calls.append(argv)
            if ui_rc and argv[0].endswith("apply-ui"):
                return subprocess.CompletedProcess(argv, ui_rc, stdout="", stderr=ui_err)
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        with mock.patch.object(self.sb.subprocess, "run", side_effect=fake_run):
            self.sb._seed_configs(REPO, paths, self.sb.DEFAULT_WALLPAPER, theme)
        return paths, calls

    def test_parse_monitors_accepts_valid_specs_and_rejects_invalid(self):
        specs = self.sb.parse_monitors("1920x1080, 2560x1440@144@1.25")
        self.assertEqual(len(specs), 2)
        self.assertEqual((specs[0].width, specs[0].height, specs[0].refresh_hz, specs[0].scale), (1920, 1080, 60, 1.0))
        self.assertEqual((specs[1].width, specs[1].height, specs[1].refresh_hz, specs[1].scale), (2560, 1440, 144, 1.25))
        for bad in ("", "bad", "100x100", "1920x1080@0", "1920x1080@60@-1"):
            with self.assertRaises(self.sb.HalError):
                self.sb.parse_monitors(bad)

    def test_status_cleans_stale_marker_and_verifies_comm(self):
        with tempfile.TemporaryDirectory(prefix="test-sb-stale-") as td:
            rt = Path(td)
            stale_root = Path(tempfile.mkdtemp(prefix="hs-", dir="/tmp"))
            self.addCleanup(shutil.rmtree, stale_root, True)
            marker = rt / self.sb.MARKER_NAME
            marker.write_text(
                json.dumps({
                    "hyprlandPid": os.getpid(),
                    "waylandDisplay": "wayland-99",
                    "runtimeDir": str(rt),
                    "root": str(stale_root),
                }),
                encoding="utf-8",
            )
            with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(rt)}):
                # Current process is python3, not Hyprland — recycled/mismatched PID must be treated as dead.
                self.assertFalse(self.sb.is_pid_alive(os.getpid(), "Hyprland"))
                res, rc = self.sb.op_sandbox(["status"])
            self.assertIsNone(rc)
            self.assertEqual(res, {"running": False})
            self.assertFalse(marker.exists())
            self.assertFalse(stale_root.exists())

    def test_start_blocks_nested_sandbox(self):
        with mock.patch.dict(os.environ, {"HAL_SANDBOX": "1"}), self.assertRaises(self.sb.HalError) as ctx:
            self.sb.op_sandbox(["start"])
        self.assertIn("already running inside a HAL sandbox", str(ctx.exception))

    def test_cli_sandbox_exec_preserves_inner_flags(self):
        seen: list[list[str]] = []

        def fake_op(argv: list[str]):
            seen.append(argv)
            return None, 0

        with mock.patch.object(self.sb, "op_sandbox", side_effect=fake_op):
            rc = self.cli.main(["sandbox", "exec", "hal", "health", "--json", "--help"])
        self.assertEqual(rc, 0)
        self.assertEqual(seen, [["exec", "hal", "health", "--json", "--help"]])

    def test_detect_host_sandbox_monitor_matches_special_tile_and_refresh(self):
        mons = [{"name": "DP-1", "width": 2560, "height": 1440, "scale": 1.0, "transform": 0, "refreshRate": 69.92, "reserved": [0, 30, 0, 0], "focused": True}]

        with (
            mock.patch.object(self.sb, "_resolve_host_hypr_env", return_value={"HYPRLAND_INSTANCE_SIGNATURE": "h"}),
            mock.patch.object(self.sb.ipc, "hypr_json", return_value=mons),
            mock.patch.object(self.sb.ipc, "find_bin", return_value="hyprctl"),
            mock.patch.object(self.sb.ipc, "run_json", return_value={"int": 2}),
        ):
            spec = self.sb._detect_host_sandbox_monitor(Path("/tmp"))
        self.assertEqual((spec.width, spec.height, spec.refresh_hz, spec.scale), (2460, 1310, 70, 1.0))

    def test_seed_configs_applies_theme_with_set_flag_and_raises_on_error(self):
        self.assertEqual(self.sb.DEFAULT_THEME, "catppuccin")
        paths, calls = self._seed_sandbox("dracula")
        ui_calls = [c for c in calls if c[0].endswith("apply-ui")]
        self.assertEqual(len(ui_calls), 1)
        self.assertEqual(ui_calls[0][1:], ["--set=theme.name=dracula", "--no-reload"])
        # Config subdirs must be real dirs (not symlinks to repo) so apply-ui never mutates the repo.
        self.assertFalse((paths.config / "btop").is_symlink())
        self.assertFalse((paths.config / "ghostty").is_symlink())
        self.assertEqual((paths.cache / "wallpaper/current").read_text(encoding="utf-8").strip().split("/")[-1], "dracula.webp")

        with self.assertRaises(self.sb.HalError) as ctx:
            self._seed_sandbox("bogus", ui_rc=1, ui_err="unknown theme: bogus")
        self.assertIn("unknown theme: bogus", str(ctx.exception))

    def test_multi_session_isolation_list_and_exec_id_parsing(self):
        self.assertEqual(self.sb._split_exec_args(["--id", "proj-a", "hal", "health", "--id", "x"]), ("proj-a", ["hal", "health", "--id", "x"]))
        self.assertEqual(self.sb._split_exec_args(["--id=proj-b", "--", "--id", "inner"]), ("proj-b", ["--id", "inner"]))
        with self.assertRaises(self.sb.HalError):
            self.sb._validate_session_id("../escape")
        self.assertTrue(self.sb._validate_session_id("auto", allow_auto=True).startswith("s-"))
        # Regression: temp root must stay short regardless of session_id so Hyprland .socket2.sock fits AF_UNIX 108-byte sun_path.
        long_id = "a" * 32
        self.assertEqual(self.sb._validate_session_id(long_id), long_id)
        self.assertNotIn('f"hs-{session_id}-"', (REPO / "home/.local/lib/hal/sandbox.py").read_text(encoding="utf-8"))

        with tempfile.TemporaryDirectory() as tmp:
            rt = Path(tmp)
            st_a = self.sb.SandboxState(
                session_id="alpha", hyprland_pid=101, quickshell_pid=None, dbus_pid=None,
                wayland_display="wayland-a", hyprland_signature="sa", runtime_dir=str(rt),
                root=str(rt / "hs-a"), repo=str(REPO), monitors=["HEADLESS-1:2460x1310@70@1"],
                auto_monitors=True, started_at=0.0, env={"HAL_SANDBOX": "1"},
            )
            st_b = dataclasses.replace(st_a, session_id="beta", hyprland_pid=202, wayland_display="wayland-b", hyprland_signature="sb")
            with mock.patch.object(self.sb, "_is_state_live", return_value=True), mock.patch.object(self.sb, "_is_peeking", return_value=False):
                self.sb._write_state(st_a, rt)
                self.sb._write_state(st_b, rt)
                summary = json.loads((rt / self.sb.MARKER_NAME).read_text(encoding="utf-8"))
                self.assertEqual(summary["count"], 2)
                self.assertEqual(summary["sessions"], ["alpha", "beta"])
                with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(rt)}):
                    listed, _ = self.sb.op_sandbox(["list"])
                    self.assertEqual(listed["count"], 2)
                    self.assertEqual([s["id"] for s in listed["sessions"]], ["alpha", "beta"])
                    with self.assertRaises(self.sb.HalError):
                        self.sb._resolve_target_session(None, rt)
                    self.assertEqual(self.sb._resolve_target_session("beta", rt), "beta")

    def test_native_peek_lifecycle_and_pid_check_guards_comm(self):
        with tempfile.TemporaryDirectory() as tmp:
            rt = Path(tmp)
            st = self.sb.SandboxState(
                session_id="proj", hyprland_pid=111, quickshell_pid=222, dbus_pid=333,
                wayland_display="wayland-1", hyprland_signature="sig", runtime_dir=str(rt),
                root=str(rt / "hs-proj"), repo=str(REPO), monitors=["HEADLESS-1:2460x1310@70@1"],
                auto_monitors=True, started_at=0.0, env={"HAL_SANDBOX": "1"},
            )
            evals: list[str] = []
            runs: list[list[str]] = []
            host_client = {"class": "aquamarine", "title": "aquamarine - PEEK-proj", "mapped": True, "size": [1820, 950]}
            with (
                mock.patch.object(self.sb, "_is_state_live", return_value=True),
                mock.patch.object(self.sb, "_find_host_peek_client", side_effect=[None, host_client]),
                mock.patch.object(self.sb.ipc, "find_bin", return_value="hyprctl"),
                mock.patch.object(self.sb.ipc, "run", side_effect=lambda cmd, **_kw: runs.append(cmd) or subprocess.CompletedProcess(cmd, 0)),
                mock.patch.object(self.sb.ipc, "hypr_eval", side_effect=lambda lua, **_kw: evals.append(lua)),
            ):
                updated = self.sb._open_peek_output(st, {"HYPRLAND_INSTANCE_SIGNATURE": "h"}, rt)
            self.assertEqual(updated.monitors, ["HEADLESS-1:1820x950@70@1"])
            self.assertIn(["hyprctl", "output", "create", "wayland", "PEEK-proj"], runs)
            self.assertTrue(any('mode = "1820x950@70"' in e for e in evals))
            self.assertTrue(any('mirror = "HEADLESS-1"' in e for e in evals))

            evals.clear()
            runs.clear()
            with (
                mock.patch.object(self.sb.ipc, "run_json", return_value=[{"name": "HEADLESS-1"}, {"name": "PEEK-proj"}]),
                mock.patch.object(self.sb.ipc, "find_bin", return_value="hyprctl"),
                mock.patch.object(self.sb.ipc, "hypr_eval", side_effect=lambda lua, **_kw: evals.append(lua)),
                mock.patch.object(self.sb.ipc, "run", side_effect=lambda cmd, **_kw: runs.append(cmd) or subprocess.CompletedProcess(cmd, 0)),
            ):
                self.assertTrue(self.sb._close_peek_output(updated))
            self.assertTrue(any('mirror = ""' in e for e in evals))
            self.assertIn(["hyprctl", "output", "remove", "PEEK-proj"], runs)

        # PID reuse guard: is_pid_alive rejects recycled PIDs whose comm does not match.
        with mock.patch.object(self.sb.ipc, "read_proc_stat", return_value=("bash", "S")):
            self.assertFalse(self.sb.is_pid_alive(9999, self.sb._QS_COMMS))
            self.assertFalse(self.sb.is_pid_alive(9999, "Hyprland"))
        with mock.patch.object(self.sb.ipc, "read_proc_stat", return_value=("quickshell", "S")):
            self.assertTrue(self.sb.is_pid_alive(9999, self.sb._QS_COMMS))

    def test_smoke_sandbox_opens_panels_checks_health_and_stops(self):
        self.assertEqual(self.sb.DEFAULT_SMOKE_MONITORS, "1920x1080@60@1.25,2560x1440@60@1.0")
        fake_state = self.sb.SandboxState(
            hyprland_pid=111, quickshell_pid=222, dbus_pid=333,
            wayland_display="wayland-1", hyprland_signature="sig", runtime_dir="/tmp/r",
            root="/tmp/sb", repo="/tmp/repo",
            monitors=["HEADLESS-1:1920x1080@60@1.25", "HEADLESS-2:2560x1440@60@1"],
            started_at=0.0, env={"HAL_SANDBOX": "1"},
        )
        stopped: list[str] = []
        started_monitors: list[str] = []

        def fake_hal_json(_env, *argv):
            if argv[:2] == ("monitor", "layout"):
                return {"monitors": [{"name": "HEADLESS-1"}, {"name": "HEADLESS-2"}], "layout": {"valid": True}}
            return {"healthy": True, "runtimeErrors": {"errors": 0, "warnings": 0}}

        with (
            mock.patch.object(self.sb, "read_state", return_value=None),
            mock.patch.object(self.sb, "_start_sandbox", side_effect=lambda ns: started_monitors.append(ns.monitors)),
            mock.patch.object(self.sb, "_require_live_state", return_value=fake_state),
            mock.patch.object(self.sb, "_wait_layers_on", return_value={"HEADLESS-1": 1, "HEADLESS-2": 1}),
            mock.patch.object(self.sb, "_smoke_panels", return_value=["launcher", "actions"]),
            mock.patch.object(self.sb, "_smoke_launcher_keys", return_value=True),
            mock.patch.object(self.sb, "_smoke_settings_and_theme", return_value={"prefsReset": True, "themeSwitched": True}),
            mock.patch.object(self.sb, "_smoke_quickapp_fullscreen_osd", return_value={"fullscreenVerified": True}),
            mock.patch.object(self.sb, "_smoke_notifications", return_value=True),
            mock.patch.object(self.sb, "_smoke_monitor_hotplug", return_value=True),
            mock.patch.object(self.sb, "_smoke_hal_json", side_effect=fake_hal_json),
            mock.patch.object(self.sb, "_stop_sandbox", side_effect=lambda ns=None: stopped.append(getattr(ns, "id", "default"))),
        ):
            res, rc = self.sb.op_sandbox(["smoke", "--repo", "/tmp/repo"])
        self.assertIsNone(rc)
        self.assertTrue(res["ok"])
        self.assertEqual(started_monitors, [self.sb.DEFAULT_SMOKE_MONITORS])
        self.assertEqual(res["panelsChecked"], 2)
        self.assertTrue(res["hotplugChecked"])
        self.assertEqual(stopped, ["default"])

    def test_compare_png_ssim_detects_structural_changes_and_size_mismatch(self):
        def make_img(w: int, h: int, bg: tuple[int, int, int], rect: tuple[int, int, int, int, tuple[int, int, int]] | None = None) -> bytearray:
            buf = bytearray(bytes(bg) * (w * h))
            if rect:
                x0, y0, x1, y1, col = rect
                row = bytes(col) * (x1 - x0)
                for y in range(y0, y1):
                    buf[(y * w + x0) * 3 : (y * w + x1) * 3] = row
            return buf

        with tempfile.TemporaryDirectory(prefix="test-ssim-") as td:
            p_base, p_same, p_diff, p_small, p_out = (
                Path(td) / n for n in ("base.png", "same.png", "diff.png", "small.png", "out.diff.png")
            )
            base_buf = make_img(128, 128, (30, 30, 46), (16, 16, 112, 64, (137, 180, 250)))
            diff_buf = make_img(128, 128, (30, 30, 46), (20, 20, 110, 110, (243, 139, 168)))
            self.sb._write_png_rgb(p_base, 128, 128, base_buf)
            self.sb._write_png_rgb(p_same, 128, 128, base_buf)
            self.sb._write_png_rgb(p_diff, 128, 128, diff_buf)
            self.sb._write_png_rgb(p_small, 64, 64, make_img(64, 64, (0, 0, 0)))

            ssim_same, ratio_same = self.sb._compare_png_ssim(p_base, p_same, p_out)
            self.assertEqual((ssim_same, ratio_same), (1.0, 0.0))
            self.assertFalse(p_out.exists())

            ssim_diff, ratio_diff = self.sb._compare_png_ssim(p_base, p_diff, p_out)
            self.assertLess(ssim_diff, 0.90)
            self.assertGreater(ratio_diff, 0.25)
            self.assertTrue(p_out.is_file())

            with self.assertRaises(self.sb.HalError):
                self.sb._compare_png_ssim(p_base, p_small, p_out)

    def test_detect_repo_defaults_to_repo_root(self):
        self.assertEqual(self.sb._detect_repo(None), REPO)

    def test_prewarm_peek_opens_native_wayland_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            rt, root = Path(tmp) / "run", Path(tmp) / "sb"
            (root / "logs").mkdir(parents=True)
            rt.mkdir(parents=True)
            st = self.sb.SandboxState(
                session_id="alpha", hyprland_pid=111, quickshell_pid=222, dbus_pid=333,
                wayland_display="wayland-1", hyprland_signature="sig", runtime_dir=str(rt),
                root=str(root), repo=str(REPO), monitors=["HEADLESS-1:2460x1310@70@1"],
                auto_monitors=True, started_at=0.0, env={"HAL_SANDBOX": "1"},
            )
            with (
                mock.patch.object(self.sb, "_resolve_host_hypr_env", return_value={"HYPRLAND_INSTANCE_SIGNATURE": "host"}),
                mock.patch.object(self.sb, "_open_peek_output", return_value=st) as open_mock,
            ):
                updated = self.sb._prewarm_peek(st, rt)
            self.assertEqual(updated.session_id, "alpha")
            open_mock.assert_called_once_with(st, {"HYPRLAND_INSTANCE_SIGNATURE": "host"}, rt)

    def test_prune_old_recordings_removes_files_older_than_30_days(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp)
            now = 2_000_000_000.0
            old_mp4 = rec_dir / "sandbox-old.mp4"
            fresh_mp4 = rec_dir / "sandbox-fresh.mp4"
            note = rec_dir / "keep.txt"
            for p in (old_mp4, fresh_mp4, note):
                p.write_bytes(b"x")
            os.utime(old_mp4, (now - 31 * 86400, now - 31 * 86400))
            os.utime(fresh_mp4, (now - 5 * 86400, now - 5 * 86400))
            os.utime(note, (now - 60 * 86400, now - 60 * 86400))

            removed = self.sb._prune_old_recordings(rec_dir, now=now)
            self.assertEqual(removed, 1)
            self.assertFalse(old_mp4.exists())
            self.assertTrue(fresh_mp4.exists())
            self.assertTrue(note.exists())

    def test_stop_recording_sends_sigint_to_finalize_mp4(self):
        import signal

        sent: list[tuple[int | None, tuple[str, ...], int]] = []
        with (
            mock.patch.object(self.sb, "is_pid_alive", side_effect=[True, False]),
            mock.patch.object(self.sb, "_signal_pid", side_effect=lambda pid, comm, sig: sent.append((pid, comm, sig))),
        ):
            self.sb._stop_recording(4321)
        self.assertEqual(sent, [(4321, self.sb._REC_COMMS, signal.SIGINT)])

    def test_smoke_uses_only_valid_hal_commands(self):
        import ast

        from hal.help import COMMANDS

        valid = {spec.name for spec in COMMANDS}
        tree = ast.parse((REPO / "home/.local/lib/hal/sandbox.py").read_text(encoding="utf-8"))
        invoked: list[str] = []
        for node in ast.walk(tree):
            if (
                isinstance(node, ast.Call)
                and isinstance(node.func, ast.Name)
                and node.func.id == "_smoke_hal_json"
                and len(node.args) >= 2
                and isinstance(node.args[1], ast.Constant)
                and isinstance(node.args[1].value, str)
            ):
                invoked.append(node.args[1].value)
        self.assertTrue(invoked)
        unknown = sorted({cmd for cmd in invoked if cmd not in valid})
        self.assertEqual(unknown, [], f"sandbox smoke calls unknown hal command(s): {unknown}")

        calls: list[tuple[str, ...]] = []
        state = {"barPosition": "top", "theme": self.sb.DEFAULT_THEME}

        def fake_hal(_env, *argv):
            calls.append(argv)
            if argv[:2] == ("settings", "set"):
                state[argv[2]] = argv[3]
            elif argv[:2] == ("settings", "reset"):
                state[argv[2]] = "top"
            elif argv[:2] == ("settings", "get"):
                return {"value": state[argv[2]]}
            elif argv == ("theme",):
                return {"theme": state["theme"]}
            elif argv[0] == "theme" and len(argv) == 2 and argv[1] not in {"set", "reset", "status"}:
                state["theme"] = argv[1]
            return {"ok": True}

        with mock.patch.object(self.sb, "_smoke_hal_json", side_effect=fake_hal):
            res = self.sb._smoke_settings_and_theme({})
        self.assertEqual(res, {"prefsReset": True, "themeSwitched": True})
        self.assertEqual(state, {"barPosition": "top", "theme": self.sb.DEFAULT_THEME})
        self.assertTrue(all(c[0] in valid for c in calls))

    def test_audio_spectrum_separates_bass_and_treble_sine_waves(self):

        spec = load_module("audio_spectrum", LIB_DIR / "audio-spectrum.py")
        sr = spec.SAMPLE_RATE
        n = spec.WINDOW
        bass = array.array("h", (int(20000 * math.sin(2 * math.pi * 130 * i / sr)) for i in range(n)))
        treble = array.array("h", (int(20000 * math.sin(2 * math.pi * 5800 * i / sr)) for i in range(n)))
        bass_bands = spec.compute_bands(bass)
        treble_bands = spec.compute_bands(treble)
        self.assertEqual(len(bass_bands), 9)
        self.assertEqual(bass_bands.index(max(bass_bands)), 1)
        self.assertEqual(treble_bands.index(max(treble_bands)), 7)
        self.assertGreater(bass_bands[1], 0.5)
        self.assertGreater(treble_bands[7], 0.5)
        # Quiet broadband audio (e.g. voice/YouTube) still reaches a lively bar amplitude via AGC.
        quiet_mix = array.array(
            "h",
            (int(2200 * (math.sin(2 * math.pi * 250 * i / sr) + 0.4 * math.sin(2 * math.pi * 3200 * i / sr))) for i in range(n)),
        )
        scaled, _ = spec._scale_frame(spec.compute_bands(quiet_mix), 0.25)
        self.assertGreater(scaled[2], 0.55)
        self.assertGreater(scaled[6], 0.55)
        # Regression (HAL-347): pw-cat accepts -P/--properties + --raw, never --stream-properties,
        # and main() must surface non-zero pw-cat startup failures instead of exiting 0 silently.
        self.assertIn("--raw", spec.PW_CAT_CMD)
        self.assertIn("-P", spec.PW_CAT_CMD)
        self.assertNotIn("--stream-properties", spec.PW_CAT_CMD)
        fake_proc = mock.Mock()
        fake_proc.stdout = io.BytesIO(b"")
        fake_proc.poll.return_value = 1
        fake_proc.returncode = 1
        with mock.patch.object(spec.subprocess, "Popen", return_value=fake_proc):
            self.assertEqual(spec.main(), 1)

    def test_sandbox_start_visualize_sets_qsg_env_and_rejects_invalid(self):
        import argparse

        for mode in ("changes", "overdraw", "batches"):
            ns = self.sb._parse_subargs("hal sandbox start", self.sb._START_ARGS, ["--visualize", mode])
            self.assertEqual(ns.visualize, mode)
        with self.assertRaises(self.sb.HalError) as ctx:
            self.sb._parse_subargs("hal sandbox start", self.sb._START_ARGS, ["--visualize", "bogus"])
        self.assertEqual(ctx.exception.code, 2)

        spawned: list[tuple[list[str], dict[str, str]]] = []

        def fake_spawn(argv, env, _log):
            spawned.append((argv, dict(env)))
            return mock.Mock(pid=1000 + len(spawned), poll=lambda: None)

        with tempfile.TemporaryDirectory(prefix="test-sb-vis-") as td:
            rt = Path(td)
            ns = argparse.Namespace(
                id="vis", monitors="1920x1080", repo=str(REPO), wallpaper="none", theme=self.sb.DEFAULT_THEME,
                visualize="overdraw", no_shell=False, no_peek=True, no_record=True, reuse=False,
            )
            with (
                mock.patch.object(self.sb, "_resolve_host_wayland", return_value=rt / "wayland-0"),
                mock.patch.object(self.sb, "_seed_configs"),
                mock.patch.object(self.sb, "_start_private_dbus", return_value=(mock.Mock(pid=999), "unix:path=/tmp/b")),
                mock.patch.object(self.sb, "_spawn_logged", side_effect=fake_spawn),
                mock.patch.object(self.sb, "_wait_hyprland", return_value=("sig", "wayland-1")),
                mock.patch.object(self.sb, "_configure_headless_monitors", return_value=["HEADLESS-1:1920x1080@60@1"]),
                mock.patch.object(self.sb, "_wait_quickshell"),
                mock.patch.object(self.sb.ipc, "find_bin", side_effect=lambda n: n),
            ):
                state = self.sb._launch_sandbox(ns, self.sb.parse_monitors("1920x1080"), REPO, rt, session_id="vis")
            self.addCleanup(shutil.rmtree, state.root, True)

        self.assertEqual(state.visualize, "overdraw")
        self.assertNotIn("QSG_VISUALIZE", state.env)
        hypr_call, qs_call = spawned[0], spawned[1]
        self.assertNotIn("QSG_VISUALIZE", hypr_call[1])
        self.assertEqual(qs_call[1].get("QSG_VISUALIZE"), "overdraw")
        with mock.patch.object(self.sb, "is_pid_alive", return_value=True), mock.patch.object(self.sb, "_is_peeking", return_value=False):
            self.assertEqual(self.sb._status_payload(state, Path("/tmp"))["visualize"], "overdraw")
            self.assertNotIn("visualize", self.sb._status_payload(dataclasses.replace(state, visualize=None), Path("/tmp")))



