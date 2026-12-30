import contextlib
import io
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from _common import LIBEXEC_DIR, _read_json, load_module


class TestShellDebug(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sd = load_module("shell_debug_unit", LIBEXEC_DIR / "shell-debug")

    def _journal_ev(
        self,
        msg: str = "",
        *,
        unit: str | None = None,
        ident: str | None = None,
        prio: str | None = None,
        **extra: str,
    ):
        entry = {"MESSAGE": msg, **extra}
        if unit is not None:
            entry["_SYSTEMD_USER_UNIT"] = unit
        if ident is not None:
            entry["SYSLOG_IDENTIFIER"] = ident
        if prio is not None:
            entry["PRIORITY"] = prio
        return self.sd.parse_systemd_journal_entry(entry)

    def test_quickshell_parser_classifies_and_filters_noise(self):
        ev = self.sd.parse_quickshell_line(
            "\x1b[33mWARN\x1b[0m scene: @views/actionmenu/SoundSubView.qml[634:-1]: "
            "TypeError: Cannot read property 'length' of null"
        )
        self.assertIsNotNone(ev)
        self.assertEqual(ev["severity"], "error")
        self.assertEqual(ev["location"], "views/actionmenu/SoundSubView.qml:634")
        self.assertEqual(ev["message"], "TypeError: Cannot read property 'length' of null")

        warn = self.sd.parse_quickshell_line(
            "  WARN scene: @Audio.qml[30:2]: Unable to assign [undefined] to double"
        )
        self.assertIsNotNone(warn)
        self.assertEqual(warn["severity"], "warn")
        self.assertEqual(warn["location"], "Audio.qml:30")

        # Known benign third-party noise is ignored.
        self.assertIsNone(
            self.sd.parse_quickshell_line(
                "WARN scene: QML QQuickImage* at @widgets/NotificationCard.qml[267:3]: "
                "Cannot open: file:///tmp/org.chromium.Chromium.scoped_dir.abc/icon.png"
            )
        )
        self.assertIsNone(
            self.sd.parse_quickshell_line(
                "WARN quickshell.dbus.properties: Error updating property org.kde.StatusNotifierItem:IconName"
            )
        )

    def test_hyprland_and_systemd_parsers(self):
        hev = self.sd.parse_hyprland_line(
            "[ERR] lua error: hyprland/workspaces.lua:412: attempt to index a nil value (local 'ws')"
        )
        self.assertIsNotNone(hev)
        self.assertEqual(hev["source"], "hyprland")
        self.assertEqual(hev["location"], "hyprland/workspaces.lua:412")
        self.assertIsNone(
            self.sd.parse_hyprland_line("ERR from aquamarine ]: drm: Cannot commit when a page-flip is awaiting")
        )

        # Skips self/quickshell, PAM .scope failures, and test probe cleanTimersEv coredumps.
        self.assertIsNone(self._journal_ev("x", unit="quickshell.service"))
        self.assertIsNone(self._journal_ev("x", unit="shell-debug.service"))
        self.assertIsNone(self._journal_ev("pam_unix(sudo:auth): conversation failed", unit="app-ghostty.scope"))
        self.assertIsNone(
            self._journal_ev(
                "Process 123 (Hyprland) dumped core\n#1 _ZN6Config3Lua14CConfigManager11cleanTimersEv",
                ident="systemd-coredump",
            )
        )
        dump = self._journal_ev(
            "Process 999 (waybar) of user 1000 dumped core.\nStack trace...",
            ident="systemd-coredump",
            prio="2",
        )
        self.assertIsNotNone(dump)
        self.assertEqual(dump["message"], "Process (waybar) dumped core")

    def test_event_store_dedup_cooldown_and_clear(self):
        with tempfile.TemporaryDirectory(prefix="test-shell-debug-") as td:
            store = self.sd.EventStore(Path(td), cooldown_sec=60.0)
            ev1 = self.sd.parse_quickshell_line(
                "WARN scene: @views/launcher/Arrangement.qml[160:-1]: "
                "TypeError: Property 'follow' of object QQuickRectangle(0x7f112233) is not a function"
            )
            ev2 = self.sd.parse_quickshell_line(
                "WARN scene: @views/launcher/Arrangement.qml[160:-1]: "
                "TypeError: Property 'follow' of object QQuickRectangle(0x7faabbcc) is not a function"
            )
            self.assertEqual(ev1["fingerprint"], ev2["fingerprint"])

            notify1, count1 = store.record(ev1, now_mono=100.0)
            notify2, count2 = store.record(ev2, now_mono=110.0)
            notify3, count3 = store.record(ev2, now_mono=165.0)
            self.assertTrue(notify1)
            self.assertFalse(notify2)
            self.assertTrue(notify3)
            self.assertEqual((count1, count2, count3), (1, 2, 3))

            summary = _read_json(Path(td) / "summary.json")
            self.assertEqual(summary["errors"], 3)
            self.assertEqual(summary["unique"], 1)

            store.clear()
            cleared = _read_json(Path(td) / "summary.json")
            self.assertEqual(cleared["total"], 0)
            self.assertEqual(cleared["unique"], 0)

    def test_quickshell_assembler_coalesces_caused_by_and_resolves_on_reload(self):
        asm = self.sd.QuickshellLogAssembler(flush_sec=0.15)
        lines = [
            " ERROR: Failed to load configuration",
            " ERROR:   caused by @shell.qml[10:2]: Type WallpaperView unavailable",
            " ERROR:   caused by @views/WallpaperView.qml[-1:-1]: Type Audio unavailable",
            " ERROR:   caused by @Audio.qml[7:1]: Script qs:@/qs/AudioModel.js unavailable",
            " ERROR:   caused by @AudioModel.js[-1:-1]: File not found",
        ]
        emitted: list[dict] = []
        for idx, line in enumerate(lines):
            evs, reloaded = asm.feed(line, now_mono=10.0 + idx * 0.01)
            emitted.extend(evs)
            self.assertFalse(reloaded)
        self.assertEqual(emitted, [])
        self.assertEqual(asm.flush(now_mono=10.10), [])
        emitted.extend(asm.flush(now_mono=10.25))
        self.assertEqual(len(emitted), 1)
        self.assertEqual(emitted[0]["location"], "AudioModel.js")
        self.assertEqual(emitted[0]["message"], "Failed to load configuration: File not found")
        self.assertTrue(emitted[0]["reload_error"])

        # Clean reload signal is detected and resolves only reload errors, preserving runtime warnings.
        with tempfile.TemporaryDirectory(prefix="test-shell-debug-reload-") as td:
            store = self.sd.EventStore(Path(td), cooldown_sec=60.0)
            store.record(emitted[0], now_mono=10.25)
            runtime_warn = self.sd.parse_quickshell_line(
                '  WARN scene: @Bar.qml[42:2]: Binding loop detected for property "width"'
            )
            store.record(runtime_warn, now_mono=10.30)

            evs2, reloaded = asm.feed("  INFO: Configuration Loaded", now_mono=11.0)
            self.assertEqual(evs2, [])
            self.assertTrue(reloaded)
            self.assertEqual(store.resolve_reload_errors(), 1)
            summary = _read_json(Path(td) / "summary.json")
            self.assertEqual((summary["errors"], summary["warnings"], summary["unique"]), (0, 1, 1))

    def test_notification_batcher_coalesces_bursts_and_formats_summary(self):
        batcher = self.sd.NotificationBatcher(batch_sec=0.5, max_wait_sec=1.5)
        e1 = self.sd.parse_quickshell_line("  WARN scene: @Audio.qml[34:2]: Unable to assign [undefined] to double")
        e2 = self.sd.parse_quickshell_line("  ERROR: @Bar.qml[12:2]: TypeError: Cannot read property 'x' of null")
        batcher.add(e1, 1, now_mono=100.0)
        batcher.add(e2, 2, now_mono=100.2)
        self.assertEqual(batcher.pop_ready(now_mono=100.5), [])

        ready = batcher.pop_ready(now_mono=100.75)
        self.assertEqual(len(ready), 2)
        urgency, title, body, snippet = self.sd.format_batch_notification(ready, Path("/tmp/errors.jsonl"))
        self.assertEqual(urgency, "critical")
        self.assertIn("1 error, 1 warning", title)
        self.assertIn("Audio.qml:34", body)
        self.assertIn("Bar.qml:12 ×2", body)
        self.assertIn("[quickshell:warn] Audio.qml:34", snippet)
        self.assertIn("[quickshell:error] Bar.qml:12", snippet)

        # Single-item batch keeps the concise single-event title format.
        u1, t1, b1, _ = self.sd.format_batch_notification([(e1, 3)], Path("/tmp/errors.jsonl"))
        self.assertEqual(u1, "normal")
        self.assertEqual(t1, "Error watcher · quickshell: Audio.qml:34 (×3)")
        self.assertIn("Unable to assign", b1)

    def test_toggle_off_preserves_stowed_unit_symlink_and_human_status_uses_error_watcher(self):
        with tempfile.TemporaryDirectory(prefix="test-shell-debug-toggle-") as td:
            root = Path(td)
            repo_unit = root / "repo/shell-debug.service"
            repo_unit.parent.mkdir(parents=True)
            repo_unit.write_text("[Unit]\nDescription=test\n", encoding="utf-8")

            cfg = root / "cfg"
            unit_link = cfg / "systemd/user/shell-debug.service"
            unit_link.parent.mkdir(parents=True)
            unit_link.symlink_to(repo_unit)
            wants_link = cfg / "systemd/user/hyprland-session.target.wants/shell-debug.service"

            calls: list[list[str]] = []

            def fake_run(cmd, **_kwargs):
                calls.append(list(cmd))
                return mock.Mock(returncode=0)

            env = {
                "XDG_CONFIG_HOME": str(cfg),
                "XDG_STATE_HOME": str(root / "state"),
                "XDG_RUNTIME_DIR": str(root / "run"),
            }
            (root / "run").mkdir(parents=True)
            with mock.patch.dict(os.environ, env, clear=False), \
                 mock.patch.object(self.sd.subprocess, "run", side_effect=fake_run):
                self.sd.cmd_toggle_or_set("on")
                self.assertTrue(wants_link.is_symlink())
                self.assertTrue(unit_link.is_symlink())

                self.sd.cmd_toggle_or_set("off")
                self.assertFalse(wants_link.exists() or wants_link.is_symlink())
                # Stowed unit symlink must never be deleted when turning Error watcher off.
                self.assertTrue(unit_link.is_symlink())
                self.assertFalse(any("disable" in c for c in calls))

                buf = io.StringIO()
                with mock.patch.object(self.sd, "is_unit_active", return_value=True), \
                     contextlib.redirect_stdout(buf):
                    self.sd.cmd_status(as_json=False)
                self.assertIn("Error watcher: on", buf.getvalue())

    def test_teardown_undefined_grace_and_external_clear_sync(self):
        asm = self.sd.QuickshellLogAssembler(flush_sec=0.15, teardown_grace_sec=2.0)
        _, reloaded = asm.feed("  INFO: Configuration Loaded", now_mono=50.0)
        self.assertTrue(reloaded)
        # Dead-context `Unable to assign [undefined]` right after reload is suppressed...
        evs_teardown, _ = asm.feed("  WARN scene: @System.qml[89:2]: Unable to assign [undefined] to int", now_mono=50.8)
        self.assertEqual(evs_teardown, [])
        # ...while real errors at reload time and runtime undefined warnings after the window are kept.
        evs_err, _ = asm.feed("  WARN scene: @Bar.qml[12:2]: TypeError: Cannot read property 'x' of null", now_mono=50.9)
        self.assertEqual(len(evs_err), 1)
        evs_late, _ = asm.feed("  WARN scene: @System.qml[89:2]: Unable to assign [undefined] to int", now_mono=53.0)
        self.assertEqual(len(evs_late), 1)

        # External `shell-debug clear` resets a long-running watcher's in-memory EventStore.
        with tempfile.TemporaryDirectory(prefix="test-shell-debug-sync-") as td:
            watcher = self.sd.EventStore(Path(td), cooldown_sec=60.0)
            watcher.record(evs_err[0], now_mono=100.0)
            self.sd.EventStore(Path(td)).clear()
            watcher.record(evs_late[0], now_mono=105.0)
            summary = _read_json(Path(td) / "summary.json")
            self.assertEqual((summary["total"], summary["errors"], summary["warnings"]), (1, 0, 1))

    def test_reload_toast_grace_delay_and_snappy_runtime_errors(self):
        batcher = self.sd.NotificationBatcher(batch_sec=0.5, max_wait_sec=1.5, reload_grace_sec=2.5)
        reload_events = [
            self.sd.parse_quickshell_line(" ERROR: Failed to load configuration"),
            self.sd.parse_quickshell_line(" WARN scene: @views/Bar.qml[12:2]: AudioView is not a type"),
            self.sd.parse_quickshell_line(" ERROR: @shell.qml[10:2]: Type WallpaperView unavailable"),
        ]
        for ev in reload_events:
            self.assertIsNotNone(ev)
            self.assertTrue(self.sd.is_reload_error_event(ev))

        runtime_err = self.sd.parse_quickshell_line(
            " WARN scene: @Bar.qml[18:2]: TypeError: Cannot read property 'x' of null"
        )
        self.assertIsNotNone(runtime_err)
        self.assertFalse(self.sd.is_reload_error_event(runtime_err))

        # Reload error stays buffered past the normal 0.5s/1.5s windows while runtime errors still toast fast.
        batcher.add(reload_events[0], 1, now_mono=100.0)
        batcher.add(runtime_err, 1, now_mono=100.1)
        self.assertEqual(batcher.pop_ready(now_mono=100.5), [])

        ready_runtime = batcher.pop_ready(now_mono=100.65)
        self.assertEqual([ev for ev, _ in ready_runtime], [runtime_err])
        self.assertTrue(batcher.has_pending)
        self.assertEqual(batcher.pop_ready(now_mono=102.0), [])

        # `INFO: Configuration Loaded` within the grace window cancels pending reload toasts cleanly.
        batcher.drop_reload_errors()
        self.assertFalse(batcher.has_pending)
        self.assertEqual(batcher.pop_ready(now_mono=103.0), [])

        # Without a clean reload, the reload error toasts once the grace window elapses.
        batcher.add(reload_events[1], 1, now_mono=200.0)
        self.assertEqual(batcher.pop_ready(now_mono=202.4), [])
        ready_reload = batcher.pop_ready(now_mono=202.5)
        self.assertEqual([ev for ev, _ in ready_reload], [reload_events[1]])

    def test_systemd_filters_bluez_teardown_hypr_no_coredump_and_terminal_scopes(self):
        # HAL-124: PipeWire BlueZ node teardown race on Bluetooth disconnect is ignored...
        for node in ("bluez_output.AA_BB_CC_DD_EE_FF.1-82", "bluez_input.AA_BB_CC_DD_EE_FF.0-83"):
            self.assertIsNone(
                self._journal_ev(f"pw.node: ({node}) running -> error (Received error event)", unit="pipewire.service", prio="3")
            )
        # ...while real PipeWire errors still alert.
        pw_real = self._journal_ev(
            "pw.node: (alsa_output.pci-0000_00_1f.3.analog-stereo-42) running -> error (Received error event)",
            unit="pipewire.service",
            prio="3",
        )
        self.assertIsNotNone(pw_real)
        self.assertEqual(pw_real["location"], "pipewire.service")

        # HAL-125: Hyprland --verify-config abnormal exit without coredump is ignored...
        self.assertIsNone(
            self._journal_ev(
                "Process 4123 (Hyprland) of user 1000 terminated abnormally without generating a coredump.",
                ident="systemd-coredump",
                prio="2",
            )
        )
        self.assertIsNone(
            self._journal_ev(
                "Process 4123 (Hyprland) of user 1000 dumped core.\n#0 unrelated_teardown",
                ident="systemd-coredump",
                prio="2",
                COREDUMP_CMDLINE="/usr/bin/Hyprland --verify-config --config /tmp/verify.lua",
            )
        )
        # ...while real Hyprland coredumps and other services' abnormal exits still alert.
        hypr_real = self._journal_ev(
            "Process 4123 (Hyprland) of user 1000 dumped core.\n#0 real_crash",
            ident="systemd-coredump",
            prio="2",
        )
        self.assertIsNotNone(hypr_real)
        self.assertEqual(hypr_real["message"], "Process (Hyprland) dumped core")
        self.assertIsNotNone(
            self._journal_ev(
                "Process 999 (waybar) of user 1000 terminated abnormally without generating a coredump.",
                ident="systemd-coredump",
                prio="2",
            )
        )

        # HAL-140: Transient interactive terminal scopes are ignored...
        for scope in (
            "app-ghostty-surface-transient-42.scope",
            "app-com.mitchellh.ghostty-12345.scope",
            "app-kitty-999.scope",
        ):
            self.assertIsNone(
                self._journal_ev("pw.conf: can't load config pipewire.conf", unit=scope, ident="pipewire", prio="3")
            )
        # ...while the terminal service unit itself and non-terminal app scopes still alert.
        self.assertIsNotNone(self._journal_ev("fatal renderer error", unit="app-com.mitchellh.ghostty.service", prio="3"))
        self.assertIsNotNone(self._journal_ev("fatal sandbox crash", unit="app-firefox-1234.scope", prio="3"))

    def test_systemd_filters_podman_and_container_scopes(self):
        for scope in (
            "libpod-conmon-6e3f0d9a8b7c4f21a0b1c2d3e4f5a6b7.scope",
            "libpod-6e3f0d9a8b7c4f21a0b1c2d3e4f5a6b7.scope",
            "crio-6e3f0d9a8b7c4f21a0b1c2d3e4f5a6b7.scope",
        ):
            self.assertIsNone(
                self._journal_ev("container stderr error line", unit=scope, ident="conmon", prio="3")
            )
        self.assertIsNotNone(self._journal_ev("real service failure", unit="my-app.service", prio="3"))

    def _make_fake_waiter(self):
        import threading

        class FakeWaiter:
            def __init__(self) -> None:
                self.returncode: int | None = None
                self.terminated = False
                self._done = threading.Event()
                self._stdout = ""

            def poll(self) -> int | None:
                return self.returncode

            def resolve(self, stdout: str, rc: int = 0) -> None:
                self._stdout = stdout
                self.returncode = rc
                self._done.set()

            def terminate(self) -> None:
                self.terminated = True
                self.returncode = -15
                self._done.set()

            def wait(self, timeout: float | None = None) -> int:
                self._done.wait(timeout)
                return self.returncode if self.returncode is not None else 0

            def communicate(self) -> tuple[str, None]:
                self._done.wait(2.0)
                return self._stdout, None

        return FakeWaiter()

    def test_notification_waiters_bounded_and_cleaned_up(self):
        import threading

        spawned = []
        copied: list[str] = []
        copied_ev = threading.Event()

        def fake_popen(cmd, **kwargs):
            self.assertEqual(cmd[0], "notify-send")
            self.assertNotIn("timeout", kwargs)
            w = self._make_fake_waiter()
            spawned.append(w)
            return w

        def fake_run(cmd, **kwargs):
            if cmd[0] == "wl-copy":
                copied.append(kwargs.get("input", ""))
                copied_ev.set()
            return mock.Mock(returncode=0)

        self.sd._cleanup_notification_waiters()
        with (
            mock.patch.object(self.sd.shutil, "which", return_value="/usr/bin/tool"),
            mock.patch.object(self.sd.subprocess, "Popen", side_effect=fake_popen),
            mock.patch.object(self.sd.subprocess, "run", side_effect=fake_run),
        ):
            cap = self.sd.MAX_NOTIFICATION_WAITERS
            for i in range(cap + 2):
                self.sd._dispatch_notification("normal", f"T{i}", f"B{i}", f"snip-{i}")

            self.assertTrue(all(w.terminated for w in spawned[:2]))
            self.assertTrue(all(not w.terminated for w in spawned[2:]))
            self.assertEqual(len(self.sd._notify_waiters), cap)

            spawned[-1].resolve("copy\n", rc=0)
            self.assertTrue(copied_ev.wait(1.0))
            self.assertEqual(copied, [f"snip-{cap + 1}"])

            self.sd._cleanup_notification_waiters()
            self.assertEqual(self.sd._notify_waiters, [])
            self.assertTrue(all(w.terminated for w in spawned[2:-1]))

    def test_clear_if_new_boot_prunes_pre_reboot_errors_but_keeps_same_boot(self):
        ev_old = self.sd._make_event("systemd", "error", "systemd-coredump", "Process (t3code) dumped core", raw="old")
        ev_new = self.sd._make_event("quickshell", "warn", "Bar.qml:10", "TypeError: test", raw="new")
        with tempfile.TemporaryDirectory(prefix="test-shell-debug-boot-") as td:
            d = Path(td)
            store_a = self.sd.EventStore(d)
            store_a.clear_if_new_boot("boot-aaa")
            store_a.record(ev_old)

            # Same-boot daemon restart keeps recorded errors intact.
            store_a2 = self.sd.EventStore(d)
            self.assertFalse(store_a2.clear_if_new_boot("boot-aaa"))
            self.assertEqual(store_a2.snapshot()["errors"], 1)

            # New kernel boot clears stale pre-boot errors and updates summary.json.
            store_b = self.sd.EventStore(d)
            self.assertTrue(store_b.clear_if_new_boot("boot-bbb"))
            summary = _read_json(d / "summary.json")
            self.assertEqual((summary["total"], summary["errors"], summary["warnings"]), (0, 0, 0))

            # New errors recorded after reboot survive same-boot restarts.
            store_b.record(ev_new)
            store_b2 = self.sd.EventStore(d)
            self.assertFalse(store_b2.clear_if_new_boot("boot-bbb"))
            self.assertEqual(store_b2.snapshot()["warnings"], 1)


