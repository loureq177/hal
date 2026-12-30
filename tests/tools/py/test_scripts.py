import array
import contextlib
import json
import math
import os
import subprocess
import tempfile
import unittest
import wave
from pathlib import Path
from unittest import mock

from _common import LIB_DIR, LIBEXEC_DIR, _read_json, load_module, require_or_skip


class TestDictationModel(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dm = load_module("dictation_model", LIB_DIR / "dictation-model.py")

    @staticmethod
    def _sine_wave(n: int, freq_hz: float, amp: float, rate: int = 16000) -> list[int]:
        return [int(amp * math.sin(2.0 * math.pi * freq_hz * i / rate)) for i in range(n)]

    def _run_watch(
        self,
        samples: list[int] | None = None,
        *,
        quiet: float = 4.0,
        kill_side_effect=None,
        pre_bands: str | None = None,
    ) -> tuple[list[str], bool]:
        with tempfile.TemporaryDirectory(prefix="test-dict-watch-") as td:
            wav_path = Path(td) / "rec.wav"
            pid_path = Path(td) / "pid"
            bands_path = Path(td) / "bands"
            pid_path.write_text("99999", encoding="utf-8")
            if pre_bands is not None:
                bands_path.write_text(pre_bands, encoding="utf-8")
            if samples is not None:
                with wave.open(str(wav_path), "wb") as w:
                    w.setnchannels(1)
                    w.setsampwidth(2)
                    w.setframerate(16000)
                    w.writeframes(array.array("h", samples).tobytes())

            triggered: list[str] = []

            class ExecStop(BaseException):
                pass

            def fake_execv(_me, argv):
                triggered.extend(argv)
                raise ExecStop()

            sleeps = [0]

            def fast_sleep(_sec):
                sleeps[0] += 1
                if sleeps[0] > 2:
                    pid_path.unlink(missing_ok=True)

            kill_kw = {"side_effect": kill_side_effect} if kill_side_effect is not None else {"return_value": None}
            with mock.patch.object(self.dm, "BANDS_FILE", str(bands_path)), \
                 mock.patch.object(self.dm.os, "kill", **kill_kw), \
                 mock.patch.object(self.dm.os, "execv", side_effect=fake_execv), \
                 mock.patch.object(self.dm.time, "sleep", side_effect=fast_sleep), \
                 contextlib.suppress(ExecStop):
                self.dm.watch(str(wav_path), str(pid_path), "99999", quiet, "/fake/dictation")
            return triggered, bands_path.exists()

    def test_wav_data_offset_handles_standard_and_extra_chunks(self):
        # Standard 44-byte PCM WAV header
        fmt = b"fmt " + (16).to_bytes(4, "little") + b"\x00" * 16
        std = b"RIFF" + (36).to_bytes(4, "little") + b"WAVE" + fmt + b"data" + (0).to_bytes(4, "little")
        self.assertEqual(self.dm.wav_data_offset(std), 44)
        # WAV with an odd-sized LIST metadata chunk before data (1-byte RIFF pad)
        extra = b"LIST" + (5).to_bytes(4, "little") + b"12345\x00"
        with_list = b"RIFF" + (50).to_bytes(4, "little") + b"WAVE" + fmt + extra + b"data" + (0).to_bytes(4, "little")
        self.assertEqual(self.dm.wav_data_offset(with_list), 12 + len(fmt) + len(extra) + 8)
        self.assertIsNone(self.dm.wav_data_offset(b"NOT_A_WAV"))

    def test_watch_cancels_when_recorder_pid_dies(self):
        triggered, bands_exists = self._run_watch(kill_side_effect=ProcessLookupError, pre_bands="1 0.1\n")
        self.assertEqual(triggered, ["/fake/dictation", "cancel", "--pid", "99999"])
        self.assertFalse(bands_exists)

    def test_watch_does_not_stop_during_continuous_speech_without_silent_prelude(self):
        sr = 16000
        # 8 s of continuous soft/normal syllable-modulated voice (~750 RMS, formants 270 + 740 Hz)
        # starting immediately at t=0 (no silent prelude to seed a noise floor).
        samples = [
            int(
                1200
                * (0.25 + 0.75 * (0.5 + 0.5 * math.sin(2.0 * math.pi * 3.5 * i / sr)))
                * (0.65 * math.sin(2.0 * math.pi * 270.0 * i / sr) + 0.35 * math.sin(2.0 * math.pi * 740.0 * i / sr))
            )
            for i in range(sr * 8)
        ]
        self.assertEqual(self._run_watch(samples, quiet=4.0)[0], [])

    def test_watch_stops_after_speech_then_silence_and_cancels_on_subsonic_rumble(self):
        sr = 16000
        # 2 s of voice followed by 5 s of low-frequency (25 Hz) laptop rumble -> must stop (not cancel).
        speech = [
            int(
                2000
                * (0.3 + 0.7 * (0.5 + 0.5 * math.sin(2.0 * math.pi * 4.0 * i / sr)))
                * (0.65 * math.sin(2.0 * math.pi * 270.0 * i / sr) + 0.35 * math.sin(2.0 * math.pi * 740.0 * i / sr))
            )
            for i in range(sr * 2)
        ]
        samples = speech + self._sine_wave(sr * 5, 25.0, 900, sr)
        self.assertEqual(self._run_watch(samples, quiet=4.0)[0], ["/fake/dictation", "stop", "--pid", "99999"])

        # Pure 6 s of 25 Hz rumble + initial DC offset pop -> must cancel (no speech).
        rumble = [
            int(max(-32000, min(32000, 8000 * math.exp(-(i / sr) / 0.3) + 900 * math.sin(2.0 * math.pi * 25.0 * i / sr))))
            for i in range(sr * 6)
        ]
        self.assertEqual(self._run_watch(rumble, quiet=4.0)[0], ["/fake/dictation", "cancel", "--pid", "99999"])

    def test_voice_level_scales_monotonically_from_silence_to_speech(self):
        rate, n = self.dm.SAMPLE_RATE, 800
        self.assertEqual(self.dm.voice_level([0] * n), 0.0)
        # Sub-noise-floor hum stays gated at zero.
        self.assertEqual(self.dm.voice_level(self._sine_wave(n, 120, 40, rate)), 0.0)
        # Soft speech < normal speech < loud peak, all clamped in [0, 1].
        s_lvl = self.dm.voice_level(self._sine_wave(n, 270, 900, rate))
        n_lvl = self.dm.voice_level(self._sine_wave(n, 270, 3500, rate))
        l_lvl = self.dm.voice_level(self._sine_wave(n, 270, 14000, rate))
        self.assertGreater(s_lvl, 0.1)
        self.assertGreater(n_lvl, s_lvl)
        self.assertGreater(l_lvl, n_lvl)
        self.assertLessEqual(l_lvl, 1.0)



class TestClipboard(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ch = load_module("clipboard_tool", LIBEXEC_DIR / "clipboard")

    def test_snippets_handles_text_and_images(self):
        with tempfile.TemporaryDirectory(prefix="test-clip-") as td:
            tmp = Path(td)

            def fake_run(cmd, **_kwargs):
                entry = cmd[2]
                if entry == "1":
                    return subprocess.CompletedProcess(cmd, 0, stdout=b"hello\nworld\n", stderr=b"")
                if entry == "2":
                    return subprocess.CompletedProcess(cmd, 0, stdout=b"\x89PNGdata", stderr=b"")
                return subprocess.CompletedProcess(cmd, 1, stdout=b"", stderr=b"")

            with mock.patch.object(self.ch.subprocess, "run", side_effect=fake_run):
                out = self.ch.snippets(tmp, ["1", "i2", "3"])
            self.assertEqual(out["1"], {"text": "hello\nworld\n", "lines": 2, "chars": 12})
            self.assertEqual(out["2"], {"image": True})
            self.assertEqual((tmp / "2").read_bytes(), b"\x89PNGdata")
            self.assertEqual(out["3"], {"text": "", "lines": 0, "chars": 0})

    def test_decode_to_and_replace_id_and_stdin_insert(self):
        with tempfile.TemporaryDirectory() as td:
            dest = Path(td) / "preview"
            calls: list[tuple[list[str], object]] = []

            def fake_run(cmd, **kwargs):
                calls.append((cmd, kwargs.get("input")))
                if cmd[:2] == ["cliphist", "decode"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout=b"hello world", stderr=b"")
                if cmd[:2] == ["hyprctl", "activewindow"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout='{"class": "firefox"}', stderr="")
                return subprocess.CompletedProcess(cmd, 0, stdout=b"", stderr=b"")

            with mock.patch.object(self.ch.subprocess, "run", side_effect=fake_run), mock.patch.object(
                self.ch.time, "sleep"
            ):
                self.assertEqual(self.ch.decode_to("42", dest), 0)
                self.assertEqual(dest.read_bytes(), b"hello world")

                self.assertEqual(self.ch.replace_id("42", b"edited"), 0)
                self.assertIn((["cliphist", "-max-items", "500", "store"], b"edited"), calls)
                self.assertIn((["cliphist", "delete"], "42\n"), calls)

                fake_stdin = mock.Mock()
                fake_stdin.buffer = mock.Mock(read=mock.Mock(return_value=b"pasted"))
                with mock.patch.object(self.ch.sys, "stdin", fake_stdin):
                    self.assertEqual(self.ch.insert("-"), 0)
                self.assertIn((["wl-copy"], b"pasted"), calls)

    def test_type_text_copies_and_pastes_by_window_class(self):
        for cls, expected_mods in (
            ("webapp-example", "CTRL"),
            ("com.mitchellh.ghostty", "CTRL SHIFT"),
        ):
            calls: list[tuple[list[str], object]] = []

            def fake_run(cmd, *, _calls=calls, _cls=cls, **kwargs):
                _calls.append((cmd, kwargs.get("input")))
                if cmd[:2] == ["hyprctl", "activewindow"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps({"class": _cls}), stderr="")
                return subprocess.CompletedProcess(cmd, 0, stdout=b"", stderr=b"")

            with mock.patch.object(self.ch.subprocess, "run", side_effect=fake_run), mock.patch.object(
                self.ch.time, "sleep"
            ):
                self.assertEqual(self.ch.type_text("🔥"), 0)

            self.assertIn((["wl-copy"], "🔥".encode()), calls)
            self.assertIn(
                (
                    ["hyprctl", "eval", f'hl.dispatch(hl.dsp.send_shortcut({{ mods = "{expected_mods}", key = "V" }}))'],
                    None,
                ),
                calls,
            )
            self.assertFalse(any(cmd[0] == "wtype" for cmd, _ in calls))

    def test_prune_stamps_new_preserves_recent_deletes_old_and_drops_stale(self):
        day, t0 = 86400, 1_700_000_000
        with tempfile.TemporaryDirectory(prefix="test-clip-prune-") as td:
            state = Path(td) / "cliphist/seen.json"
            deleted: list[str] = []
            listed = ["10\tfirst item", "11\tsecond item"]

            def fake_run(cmd, **kwargs):
                if cmd == ["cliphist", "list"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout="\n".join(listed) + "\n", stderr="")
                if cmd == ["cliphist", "delete"]:
                    deleted.append(kwargs["input"])
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                raise AssertionError(f"unexpected call {cmd}")

            with mock.patch.object(self.ch.subprocess, "run", side_effect=fake_run):
                # First run: stamps unseen IDs without deleting anything.
                self.assertEqual(self.ch.prune(days=7, state_path=state, now=t0), 0)
                self.assertEqual(deleted, [])
                self.assertEqual(_read_json(state), {"10": t0, "11": t0})

                # 6 days later: preserves entries under 7 days, stamps new ID 12, drops stale ID 11.
                listed = ["12\tnewest item", "10\tfirst item"]
                self.assertEqual(self.ch.prune(days=7, state_path=state, now=t0 + 6 * day), 0)
                self.assertEqual(deleted, [])
                self.assertEqual(_read_json(state), {"10": t0, "12": t0 + 6 * day})

                # 8 days after t0: ID 10 (> 7 days) is deleted; ID 12 (2 days old) is kept.
                self.assertEqual(self.ch.prune(days=7, state_path=state, now=t0 + 8 * day), 1)
                self.assertEqual(deleted, ["10\tfirst item\n"])
                self.assertEqual(_read_json(state), {"12": t0 + 6 * day})

    def test_prune_handles_empty_cliphist_db_and_cli_args(self):
        with tempfile.TemporaryDirectory(prefix="test-clip-empty-") as td:
            state = Path(td) / "cliphist/seen.json"
            missing = subprocess.CompletedProcess(
                ["cliphist", "list"], 1, stdout="", stderr="opening db: please store something first\n"
            )
            with mock.patch.object(self.ch.subprocess, "run", return_value=missing):
                self.assertEqual(self.ch.prune(days=7, state_path=state, now=1_700_000_000), 0)
            self.assertFalse(state.exists())

            self.assertEqual(self.ch._parse_prune_days([]), 7)
            self.assertEqual(self.ch._parse_prune_days(["--days", "14"]), 14.0)
            self.assertEqual(self.ch._parse_prune_days(["--days=3"]), 3.0)
            with self.assertRaises(SystemExit):
                self.ch._parse_prune_days(["--days", "-1"])
            with self.assertRaises(SystemExit):
                self.ch._parse_prune_days(["--unknown"])

    def test_paste_active_handles_null_activewindow(self):
        calls: list[list[str]] = []

        def fake_run(argv, **_kw):
            calls.append(argv)
            if argv[:2] == ["hyprctl", "activewindow"]:
                return subprocess.CompletedProcess(argv, 0, stdout="null", stderr="")
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        with mock.patch.object(self.ch.subprocess, "run", side_effect=fake_run):
            self.ch._paste_active()
        self.assertEqual(len(calls), 2)
        self.assertIn('mods = "CTRL"', calls[1][2])

    def test_insert_propagates_decode_failure(self):
        with mock.patch.object(self.ch.subprocess, "run", return_value=subprocess.CompletedProcess([], 3, stdout=b"")):
            self.assertEqual(self.ch.insert("42"), 3)

    def test_copy_path_decodes_to_retained_dir_and_copies_without_newline(self):
        with tempfile.TemporaryDirectory(prefix="test-clip-path-") as td:
            calls: list[tuple[list[str], object]] = []
            payloads = {
                "42": b"\x89PNG\r\n\x1a\npng-bytes",
                "43": b"RIFF\x00\x00\x00\x00WEBPwebp-bytes",
                "44": b"\xff\xd8\xff\xe0jpeg-bytes",
            }

            def fake_run(cmd, **kwargs):
                calls.append((cmd, kwargs.get("input")))
                if cmd[:2] == ["cliphist", "decode"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout=payloads[cmd[2]], stderr=b"")
                return subprocess.CompletedProcess(cmd, 0, stdout=b"", stderr=b"")

            with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": td}), mock.patch.object(
                self.ch.subprocess, "run", side_effect=fake_run
            ):
                self.assertEqual(self.ch.copy_path("42", "PNG"), 0)
                self.assertEqual(self.ch.copy_path("43"), 0)
                self.assertEqual(self.ch.copy_path("44"), 0)

            out_dir = Path(td) / "hal-clipboard"
            for entry_id, ext in (("42", "png"), ("43", "webp"), ("44", "jpg")):
                expected = out_dir / f"{entry_id}.{ext}"
                self.assertEqual(expected.read_bytes(), payloads[entry_id])
                self.assertIn((["wl-copy"], str(expected).encode()), calls)

        with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": ""}, clear=False):
            self.assertEqual(self.ch._retained_dir(), Path("/tmp/hal-clipboard"))

    def test_copy_path_rejects_bad_inputs_and_propagates_failures(self):
        with mock.patch.object(self.ch.subprocess, "run") as run_mock:
            self.assertNotEqual(self.ch.copy_path("../bad", "png"), 0)
            self.assertNotEqual(self.ch.copy_path("42", "../png"), 0)
            run_mock.assert_not_called()

        with tempfile.TemporaryDirectory(prefix="test-clip-path-fail-") as td:
            with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": td}), mock.patch.object(
                self.ch.subprocess,
                "run",
                return_value=subprocess.CompletedProcess(["cliphist", "decode", "42"], 3, stdout=b""),
            ):
                self.assertEqual(self.ch.copy_path("42", "png"), 3)
                self.assertFalse((Path(td) / "hal-clipboard" / "42.png").exists())

            def fail_copy(cmd, **_kwargs):
                if cmd[:2] == ["cliphist", "decode"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout=b"\x89PNG\r\n\x1a\n", stderr=b"")
                return subprocess.CompletedProcess(cmd, 5, stdout=b"", stderr=b"")

            with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": td}), mock.patch.object(
                self.ch.subprocess, "run", side_effect=fail_copy
            ):
                self.assertEqual(self.ch.copy_path("42", "png"), 5)



class TestBtAgent(unittest.TestCase):
    def test_rejects_pairing_when_adapter_not_pairable_and_locks_adapter(self):
        try:
            bt = load_module("bt_agent_unit", LIBEXEC_DIR / "bt-agent")
        except ImportError:
            require_or_skip(self, "requires python-dbus and python-gobject")

        set_calls: list[tuple[str, str, object]] = []

        class FakeProps:
            def __init__(self, values):
                self.values = values

            def Get(self, iface, prop):
                return self.values[(iface, prop)]

            def Set(self, iface, prop, val):
                set_calls.append((iface, prop, val))
                self.values[(iface, prop)] = val

        adapter = FakeProps({("org.bluez.Adapter1", "Pairable"): False})
        bt.lock_adapter(adapter)
        self.assertIn(("org.bluez.Adapter1", "Discoverable", False), set_calls)
        self.assertIn(("org.bluez.Adapter1", "Pairable", False), set_calls)

        class FakeBus:
            def __init__(self, pairable: bool):
                self.objects = {
                    "/org/bluez/hci0/dev_AA": FakeProps({("org.bluez.Device1", "Adapter"): "/org/bluez/hci0"}),
                    "/org/bluez/hci0": FakeProps({("org.bluez.Adapter1", "Pairable"): pairable}),
                }

            def get_object(self, _service, path):
                return self.objects[path]

        with mock.patch.object(bt.dbus, "Interface", side_effect=lambda obj, _iface: obj):
            with self.assertRaises(bt.Rejected):
                bt.check_pairable(FakeBus(False), "/org/bluez/hci0/dev_AA")
            bt.check_pairable(FakeBus(True), "/org/bluez/hci0/dev_AA")


def load_gi_module(test: unittest.TestCase, name: str, path: Path, reason: str):
    # Packages like at-spi2-core ship gi/overrides/ without python-gobject, leaving
    # an implicit PEP 420 namespace package whose `import gi` succeeds without require_version.
    try:
        import gi
    except ImportError:
        require_or_skip(test, reason)
    if not hasattr(gi, "require_version"):
        require_or_skip(test, reason)
    try:
        return load_module(name, path)
    except (ImportError, ValueError):
        require_or_skip(test, reason)



class TestWebcamOverlay(unittest.TestCase):
    def test_edge_at_detects_edges_corners_and_center(self):
        cam = load_gi_module(
            self, "webcam_overlay", LIB_DIR / "webcam-overlay.py", "GTK4/GStreamer bindings not available"
        )
        Gdk = cam.Gdk
        self.assertEqual(cam.edge_at(4, 4, 300, 200), (Gdk.SurfaceEdge.NORTH_WEST, "nwse-resize"))
        self.assertEqual(cam.edge_at(296, 4, 300, 200), (Gdk.SurfaceEdge.NORTH_EAST, "nesw-resize"))
        self.assertEqual(cam.edge_at(4, 196, 300, 200), (Gdk.SurfaceEdge.SOUTH_WEST, "nesw-resize"))
        self.assertEqual(cam.edge_at(296, 196, 300, 200), (Gdk.SurfaceEdge.SOUTH_EAST, "nwse-resize"))
        self.assertEqual(cam.edge_at(4, 100, 300, 200), (Gdk.SurfaceEdge.WEST, "ew-resize"))
        self.assertEqual(cam.edge_at(150, 196, 300, 200), (Gdk.SurfaceEdge.SOUTH, "ns-resize"))
        self.assertEqual(cam.edge_at(150, 100, 300, 200), (None, "grab"))



class TestCloudDrive(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cd = load_module("cloud_drive", LIBEXEC_DIR / "cloud-drive")

    def test_google_credentials_validation(self):
        self.assertIsNone(
            self.cd.validate_google_credentials(
                "123456-abc9xyz.apps.googleusercontent.com",
                "GOCSPX-secretValue123",
            )
        )
        self.assertIsNotNone(self.cd.validate_google_credentials("bad-id", "GOCSPX-123"))
        self.assertIsNotNone(
            self.cd.validate_google_credentials("123456-abc9xyz.apps.googleusercontent.com", "has space")
        )

    def test_nextcloud_webdav_url(self):
        self.assertEqual(
            self.cd.nextcloud_webdav_url("cloud.example.com", "alice"),
            "https://cloud.example.com/remote.php/dav/files/alice/",
        )
        self.assertEqual(
            self.cd.nextcloud_webdav_url("https://cloud.example.com/", "alice"),
            "https://cloud.example.com/remote.php/dav/files/alice/",
        )
        self.assertEqual(
            self.cd.nextcloud_webdav_url("https://dav.example.com/dav/personal", "alice"),
            "https://dav.example.com/dav/personal/",
        )

    def test_alias_resolution_shared_client_and_save_client(self):
        cfg = {
            "gdrive": {"type": "drive"},
            "Cloud": {"type": "alias", "remote": "gdrive:Docs"},
            "own": {"type": "drive", "client_id": "1-a.apps.googleusercontent.com", "client_secret": "GOCSPX-x"},
        }
        self.assertEqual(self.cd.base_of("Cloud", cfg), "gdrive")
        self.assertTrue(self.cd.shared_client("Cloud", cfg))
        self.assertFalse(self.cd.shared_client("own", cfg))
        with tempfile.TemporaryDirectory(prefix="test-cloud-client-") as td:
            cf = Path(td) / "google-client"
            self.assertEqual(self.cd.own_client(cfg, cf), ("1-a.apps.googleusercontent.com", "GOCSPX-x"))
            self.cd.save_client("2-b.apps.googleusercontent.com", "GOCSPX-y", cf)
            self.assertEqual(self.cd.own_client({}, cf), ("2-b.apps.googleusercontent.com", "GOCSPX-y"))
            self.assertEqual(cf.stat().st_mode & 0o777, 0o600)

    def test_bad_name_checks_characters_and_nonempty_folder(self):
        with tempfile.TemporaryDirectory(prefix="test-cloud-home-") as td:
            home = Path(td)
            (home / "Occupied").mkdir()
            (home / "Occupied" / "file.txt").write_text("hi", encoding="utf-8")
            (home / "Empty").mkdir()
            (home / "RegularFile").write_text("hi", encoding="utf-8")
            with mock.patch.object(self.cd, "systemctl", return_value=False):
                self.assertIsNotNone(self.cd.bad_name("bad name", {}, home))
                self.assertIsNotNone(self.cd.bad_name("Occupied", {}, home))
                self.assertIsNotNone(self.cd.bad_name("RegularFile", {}, home))
                self.assertIsNone(self.cd.bad_name("Empty", {}, home))
                self.assertIsNone(self.cd.bad_name("GoogleDrive", {}, home))



class TestNetwork(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.net = load_module("network_unit", LIBEXEC_DIR / "network")

    def test_parse_connections_handles_escaped_colons_and_primary(self):
        sample = (
            "u1:Office\\:5G:802-11-wireless:yes:wlan0\n"
            "u2:tailscale0:tun:yes:tailscale0\n"
            "u3:Work VPN:vpn:no:\n"
            "u4:WG Tunnel:wireguard:yes:wg0\n"
            "u5:tun0:tun:yes:tun0\n"
        )
        conns = self.net.parse_connections(sample)
        self.assertEqual(conns[0]["name"], "Office:5G")
        primary = self.net.active_primary_connection(conns)
        self.assertEqual(primary["uuid"], "u1")

        vpns = self.net.list_vpns(conns)
        self.assertEqual([(v["name"], v["type"], v["active"], v["source"]) for v in vpns], [
            ("WG Tunnel", "WireGuard", True, "nm"),
            ("tun0", "Tunnel", True, "external"),
            ("Work VPN", "VPN", False, "nm"),
        ])

    def test_detect_dns_preset(self):
        self.assertEqual(self.net.detect_dns_preset(False, "1.1.1.1"), "auto")
        self.assertEqual(self.net.detect_dns_preset(True, ""), "auto")
        self.assertEqual(self.net.detect_dns_preset(True, "1.1.1.1,1.0.0.1"), "cloudflare")
        self.assertEqual(self.net.detect_dns_preset(True, "9.9.9.9 149.112.112.112"), "quad9")
        self.assertEqual(self.net.detect_dns_preset(True, "194.242.2.2"), "mullvad")
        self.assertEqual(self.net.detect_dns_preset(True, "8.8.8.8 8.8.4.4"), "google")
        self.assertEqual(self.net.detect_dns_preset(True, "10.0.0.53"), "custom")



class TestDefaultApps(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.da = load_module("default_apps_unit", LIBEXEC_DIR / "default-apps")

    def test_scan_dump_and_set_preserves_symlink_target(self):
        with tempfile.TemporaryDirectory(prefix="test-default-apps-") as td:
            root = Path(td)
            apps_dir = root / "apps"
            apps_dir.mkdir()
            (apps_dir / "browser.desktop").write_text(
                "[Desktop Entry]\nName=Browser\nMimeType=text/html;x-scheme-handler/http;application/pdf;\n",
                encoding="utf-8",
            )
            (apps_dir / "reader.desktop").write_text(
                "[Desktop Entry]\nName=Reader\nMimeType=application/pdf;\n",
                encoding="utf-8",
            )
            entries = self.da.scan_desktop_entries([apps_dir])
            roles = self.da.dump_roles(entries, query_fn=lambda m: "browser.desktop" if m == "application/pdf" else "")
            pdf = next(r for r in roles if r["role"] == "pdf")
            self.assertEqual(pdf["value"], "browser.desktop")
            self.assertEqual([c["value"] for c in pdf["choices"]], ["browser.desktop", "reader.desktop"])

            repo_mime = root / "repo-mimeapps.list"
            repo_mime.write_text("[Default Applications]\napplication/pdf=browser.desktop\n", encoding="utf-8")
            user_mime = root / "mimeapps.list"
            user_mime.symlink_to(repo_mime)
            hypr_mime = root / "hyprland-mimeapps.list"
            hypr_mime.write_text("[Default Applications]\napplication/pdf=browser.desktop\n", encoding="utf-8")

            self.da.set_role("pdf", "reader.desktop", mimeapps_path=user_mime, hypr_mimeapps_path=hypr_mime)
            self.assertFalse(user_mime.is_symlink())
            self.assertIn("application/pdf=browser.desktop", repo_mime.read_text(encoding="utf-8"))
            self.assertIn("application/pdf=reader.desktop", user_mime.read_text(encoding="utf-8"))
            self.assertIn("application/pdf=reader.desktop", hypr_mime.read_text(encoding="utf-8"))



class TestAudioDevices(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ad = load_module("audio_devices_unit", LIB_DIR / "audio-devices.py")

    def test_port_availability_and_icon_classification(self):
        unplugged_mic = {
            "description": "Dock USB Audio Mono",
            "active_port": "analog-input-mic",
            "ports": [{"name": "analog-input-mic", "type": "Mic", "availability": "not available"}],
            "properties": {},
        }
        self.assertFalse(self.ad.is_port_available(unplugged_mic))
        self.assertEqual(self.ad.classify_icon(unplugged_mic, is_sink=False), "mic")

        usb_headphones = {
            "description": "USB Headphones",
            "active_port": "analog-output",
            "ports": [{"name": "analog-output", "type": "Analog", "availability": "availability unknown"}],
            "properties": {},
        }
        self.assertTrue(self.ad.is_port_available(usb_headphones))
        self.assertEqual(self.ad.classify_icon(usb_headphones, is_sink=True), "headphones")

        hdmi_sink = {
            "description": "GPU Digital Stereo",
            "active_port": "hdmi-output-0",
            "ports": [{"name": "hdmi-output-0", "type": "HDMI", "availability": "available"}],
            "properties": {},
        }
        self.assertEqual(self.ad.classify_icon(hdmi_sink, is_sink=True), "monitor")

        webcam_src = {
            "description": "Integrated Camera",
            "active_port": "",
            "ports": [],
            "properties": {"device.form_factor": "webcam"},
        }
        self.assertEqual(self.ad.classify_icon(webcam_src, is_sink=False), "webcam")

    def test_echo_cancel_wrapped_sources(self):
        raw_mic = {
            "index": 72,
            "name": "alsa_input.pci-0000_00_1f.3.analog-stereo",
            "properties": {"object.id": "69", "object.serial": "72", "media.class": "Audio/Source"},
        }
        usb_mic = {
            "index": 70,
            "name": "alsa_input.usb-headset.mono-fallback",
            "properties": {"object.id": "68", "object.serial": "70", "media.class": "Audio/Source"},
        }
        ec_source = {
            "index": 41,
            "name": "echo_cancel_source",
            "properties": {
                "node.virtual": "true",
                "node.link-group": "echo-cancel-1000-29",
                "media.class": "Audio/Source",
            },
        }
        ec_capture = {
            "index": 40,
            "source": 72,
            "properties": {
                "node.name": "echo_cancel_capture",
                "node.virtual": "true",
                "node.link-group": "echo-cancel-1000-29",
                "target.object": "alsa_input.pci-0000_00_1f.3.analog-stereo",
            },
        }
        ec_sink_monitor = {
            "index": 42,
            "source": 70,
            "properties": {
                "node.name": "echo-cancel-sink",
                "node.virtual": "true",
                "node.link-group": "echo-cancel-1000-29",
                "stream.capture.sink": "true",
                "stream.monitor": "true",
            },
        }

        # Active echo-cancel wraps only its targeted raw mic; external USB mic and monitor streams stay untouched.
        wrapped = self.ad.echo_cancel_wrapped_sources(
            [ec_source, raw_mic, usb_mic], [ec_capture, ec_sink_monitor]
        )
        self.assertEqual(wrapped, {"alsa_input.pci-0000_00_1f.3.analog-stereo": "echo_cancel_source"})

        # Without an active echo-cancel Audio/Source, raw mics are never hidden.
        self.assertEqual(self.ad.echo_cancel_wrapped_sources([raw_mic, usb_mic], [ec_capture]), {})

        # Custom node names sharing an echo-cancel link-group still resolve via target.object even before linking.
        custom_ec = {
            "index": 51,
            "name": "clean_mic",
            "properties": {"node.virtual": "true", "node.link-group": "echo-cancel-2000-7"},
        }
        unlinked_capture = {
            "index": 50,
            "source": None,
            "properties": {
                "node.name": "clean_capture",
                "node.virtual": "true",
                "node.link-group": "echo-cancel-2000-7",
                "target.object": "alsa_input.pci-0000_00_1f.3.analog-stereo",
            },
        }
        self.assertEqual(
            self.ad.echo_cancel_wrapped_sources([custom_ec, raw_mic, usb_mic], [unlinked_capture]),
            {"alsa_input.pci-0000_00_1f.3.analog-stereo": "clean_mic"},
        )


