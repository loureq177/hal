#!/usr/bin/env python3
"""Unit tests for the repository's Python tools and libraries.

Covers apply-ui, apply-apps, clipboard, and dictation-model.py in isolated
temporary directories without touching the live session.
"""

import array
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import math
import os
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest
import wave
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True

REPO = Path(__file__).resolve().parents[2]
LIB_DIR = REPO / "home/.local/lib/dotfiles"
HAL_LIB_DIR = REPO / "home/.local/lib"
BIN_DIR = REPO / "home/.local/bin"
LIBEXEC_DIR = REPO / "home/.local/libexec/hal"

for _p in (str(LIB_DIR), str(HAL_LIB_DIR)):
    if _p not in sys.path:
        sys.path.insert(0, _p)


def load_module(name: str, path: Path):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def _read_toml(path: Path) -> dict:
    with path.open("rb") as f:
        return tomllib.load(f)


def _read_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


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

    def test_on_ac_power_handles_mains_usb_pd_device_scope_and_desktop(self):
        with tempfile.TemporaryDirectory(prefix="test-power-") as td:
            root = Path(td)
            # Desktop (no battery entries): treated as plugged in.
            self.assertTrue(self.dm.on_ac_power(str(root)))

            bat = root / "BAT0"
            bat.mkdir()
            (bat / "type").write_text("Battery\n", encoding="utf-8")
            self.assertFalse(self.dm.on_ac_power(str(root)))

            # Peripheral USB device (scope=Device) must not count as AC power.
            mouse = root / "hid-mouse"
            mouse.mkdir()
            (mouse / "type").write_text("USB\n", encoding="utf-8")
            (mouse / "scope").write_text("Device\n", encoding="utf-8")
            (mouse / "online").write_text("1\n", encoding="utf-8")
            self.assertFalse(self.dm.on_ac_power(str(root)))

            # USB-C PD charger online -> AC power.
            usbc = root / "ucsi-usb"
            usbc.mkdir()
            (usbc / "type").write_text("USB_PD\n", encoding="utf-8")
            (usbc / "online").write_text("1\n", encoding="utf-8")
            self.assertTrue(self.dm.on_ac_power(str(root)))

            # USB-C offline, Mains online -> AC power.
            (usbc / "online").write_text("0\n", encoding="utf-8")
            ac = root / "ADP1"
            ac.mkdir()
            (ac / "type").write_text("Mains\n", encoding="utf-8")
            (ac / "online").write_text("1\n", encoding="utf-8")
            self.assertTrue(self.dm.on_ac_power(str(root)))

    def test_select_device_respects_power_vram_and_override(self):
        from types import SimpleNamespace

        gb = 1024**3
        igpu = SimpleNamespace(name="Vulkan0", kind="vulkan", device_type="igpu", memory_free=6 * gb)
        dgpu = SimpleNamespace(name="Vulkan1", kind="vulkan", device_type="gpu", memory_free=4 * gb)
        small_dgpu = SimpleNamespace(name="Vulkan1", kind="vulkan", device_type="gpu", memory_free=1 * gb)
        cpu = SimpleNamespace(name="CPU", kind="cpu", device_type="cpu", memory_free=16 * gb)
        model_size = int(1.4 * gb)

        self.assertIs(self.dm.select_device([igpu, dgpu, cpu], ac_power=True, model_bytes=model_size), dgpu)
        self.assertIs(self.dm.select_device([igpu, dgpu, cpu], ac_power=False, model_bytes=model_size), igpu)
        self.assertIs(self.dm.select_device([igpu, small_dgpu, cpu], ac_power=True, model_bytes=model_size), igpu)
        self.assertIsNone(self.dm.select_device([igpu, dgpu, cpu], ac_power=True, model_bytes=model_size, override="cpu"))
        self.assertIs(self.dm.select_device([igpu, dgpu, cpu], ac_power=False, model_bytes=model_size, override="gpu"), dgpu)
        self.assertIsNone(self.dm.select_device([cpu], ac_power=True, model_bytes=model_size))

    def test_recommend_model_8gb_threshold_and_override(self):
        # 8 GB nominal laptop (~7 GiB visible after UMA carveout) with Vulkan or 4 cores -> 2b.
        self.assertEqual(self.dm.recommend_model(override="", mem_mib=7000, cpu_cores=2, has_vulkan_gpu=True), "2b")
        self.assertEqual(self.dm.recommend_model(override="", mem_mib=7000, cpu_cores=4, has_vulkan_gpu=False), "2b")
        # 4 GB machine or weak 2-core CPU-only laptop -> nano.
        self.assertEqual(self.dm.recommend_model(override="", mem_mib=3800, cpu_cores=4, has_vulkan_gpu=True), "nano")
        self.assertEqual(self.dm.recommend_model(override="", mem_mib=7500, cpu_cores=2, has_vulkan_gpu=False), "nano")
        # Explicit user override always wins.
        self.assertEqual(self.dm.recommend_model(override="2b", mem_mib=3800, cpu_cores=2, has_vulkan_gpu=False), "2b")
        self.assertEqual(self.dm.recommend_model(override="nano", mem_mib=32000, cpu_cores=16, has_vulkan_gpu=True), "nano")

    def test_find_model_prefers_2b_then_nano_and_honors_override(self):
        with tempfile.TemporaryDirectory(prefix="test-models-") as td:
            root = Path(td)
            self.assertIsNone(self.dm.find_model(str(root), override=""))
            nano = root / self.dm.MODEL_FILES["nano"]
            nano.write_bytes(b"gguf")
            self.assertEqual(self.dm.find_model(str(root), override=""), str(nano))
            two_b = root / self.dm.MODEL_FILES["2b"]
            two_b.write_bytes(b"gguf")
            self.assertEqual(self.dm.find_model(str(root), override=""), str(two_b))
            self.assertEqual(self.dm.find_model(str(root), override="nano"), str(nano))

    def test_engine_falls_back_to_cpu_when_gpu_run_fails(self):
        from types import SimpleNamespace

        calls: list[str] = []

        class FakeSession:
            def __init__(self, label: str):
                self.label = label

            def run(self, _pcm, *, transcript_style="default"):
                calls.append(f"{self.label}:{transcript_style}")
                if self.label == "gpu":
                    raise RuntimeError("vulkan shader failed")
                return SimpleNamespace(text="  clean transcript  ")

            def close(self):
                pass

        class FakeModel:
            def __init__(self, _path, *, backend="auto", device=None):
                self.label = "cpu" if backend == "cpu" else device.device_type

            def session(self, *, n_threads=0):
                return FakeSession(self.label)

            def close(self):
                pass

        dgpu = SimpleNamespace(name="Vulkan1", kind="vulkan", device_type="gpu", memory_free=8 * 1024**3)
        fake_tc = SimpleNamespace(backends=lambda: [dgpu], Model=FakeModel)

        with tempfile.TemporaryDirectory(prefix="test-engine-") as td:
            model = Path(td) / "m.gguf"
            model.write_bytes(b"x" * 16)
            with mock.patch.object(self.dm, "_import_transcribe", return_value=fake_tc) as imp:
                eng = self.dm._Engine(str(model), ac_power=False, device_override="gpu")
                imp.assert_called_once_with(allow_dgpu=True)
                self.assertEqual(eng.device_type, "gpu")
                out = eng.run_pcm([0.1, 0.2])
                self.assertEqual(out, "clean transcript")
                self.assertEqual(eng.device_type, "cpu")
                self.assertEqual(calls, ["gpu:clean", "cpu:clean"])
                eng.close()

    def test_ask_waits_for_server_socket_and_fails_cleanly_on_timeout(self):
        import socket
        import threading
        import time

        with tempfile.TemporaryDirectory(prefix="test-dict-ask-") as td:
            sock_path = os.path.join(td, "dictation.sock")

            def delayed_server():
                time.sleep(0.08)
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as srv:
                    srv.bind(sock_path)
                    srv.listen(1)
                    conn, _ = srv.accept()
                    with conn:
                        conn.makefile("r", encoding="utf-8").readline()
                        conn.sendall(b"ok\nhello short")

            with mock.patch.object(self.dm, "SOCKET", sock_path):
                self.assertEqual(self.dm.ask("/tmp/a.wav", connect_timeout=0.05), 1)
                t = threading.Thread(target=delayed_server, daemon=True)
                t.start()
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    rc = self.dm.ask("/tmp/a.wav", connect_timeout=1.0)
                t.join(timeout=2.0)
                self.assertEqual((rc, buf.getvalue().strip()), (0, "hello short"))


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

    def test_type_text_saves_and_restores_text_binary_empty_and_timeout_clipboard(self):
        cases = (
            ("text/plain;charset=utf-8\n", 0, b"keep me", (["wl-copy", "--type", "text/plain;charset=utf-8"], b"keep me")),
            ("image/png\ntext/html\n", 0, b"\x89PNG\r\n\x1a\n", (["wl-copy", "--type", "image/png"], b"\x89PNG\r\n\x1a\n")),
            ("", 1, b"", (["wl-copy", "--clear"], None)),
            (None, 0, b"", None),
        )
        for types_out, list_rc, payload, expected_restore in cases:
            calls: list[tuple[list[str], object]] = []

            def fake_run(cmd, *, _calls=calls, _t=types_out, _rc=list_rc, _p=payload, **kwargs):
                _calls.append((cmd, kwargs.get("input")))
                if cmd[0] == "wl-paste" and _t is None:
                    raise subprocess.TimeoutExpired(cmd, 1.0)
                if cmd == ["wl-paste", "--list-types"]:
                    return subprocess.CompletedProcess(cmd, _rc, stdout=_t.encode(), stderr=b"")
                if cmd[:3] == ["wl-paste", "--no-newline", "--type"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout=_p, stderr=b"")
                if cmd[:2] == ["hyprctl", "activewindow"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout='{"class": "firefox"}', stderr="")
                return subprocess.CompletedProcess(cmd, 0, stdout=b"", stderr=b"")

            with mock.patch.object(self.ch.subprocess, "run", side_effect=fake_run), mock.patch.object(
                self.ch.time, "sleep"
            ):
                self.assertEqual(self.ch.type_text("hi"), 0)
            if expected_restore is None:
                self.assertNotIn((["wl-copy", "--clear"], None), calls)
            else:
                self.assertEqual(calls[-1], expected_restore)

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


class TestApplyUi(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory(prefix="test-apply-ui-")
        self.addCleanup(td.cleanup)
        self.tmp = Path(td.name)
        self.cfg = self.tmp / "config"
        self.state = self.tmp / "state"
        shutil.copytree(REPO / "home/.config/ui", self.cfg / "ui")
        self.env = {
            **os.environ,
            "XDG_CONFIG_HOME": str(self.cfg),
            "XDG_STATE_HOME": str(self.state),
        }
        self.env.pop("ARDIA_CONFIG_HOME", None)

    def run_apply_ui(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(LIBEXEC_DIR / "apply-ui"), *args],
            env=self.env if env is None else env,
            capture_output=True,
            text=True,
        )

    def _apply_ok(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        r = self.run_apply_ui(*args, env=env)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r

    def _read_toml(self, rel: str = "ui/ui.toml") -> dict:
        return _read_toml(self.cfg / rel)

    def _read_json(self, path: Path):
        return _read_json(path)

    def _make_stub_bin(self, *, with_ardia: bool = False) -> tuple[Path, Path]:
        fakebin = self.tmp / f"bin-{'ardia' if with_ardia else 'no-ardia'}"
        fakebin.mkdir(exist_ok=True)
        log = self.tmp / "ardia.log"
        # Stub out live desktop binaries so reload-path tests stay isolated from the host session.
        for name, code in (("pgrep", 1), ("pkill", 1), ("dconf", 0), ("hyprctl", 0)):
            stub = fakebin / name
            stub.write_text(f"#!/bin/sh\nexit {code}\n", encoding="utf-8")
            stub.chmod(0o755)
        if with_ardia:
            ardia = fakebin / "ardia"
            ardia.write_text(
                f"""#!{sys.executable}
import json, pathlib, sys
log = pathlib.Path({str(log)!r})
with log.open("a", encoding="utf-8") as f:
    f.write(json.dumps(sys.argv[1:]) + "\\n")
if sys.argv[1:3] == ["call", "profiles.list"]:
    print(json.dumps([{{"id": "default", "name": "Personal"}}, {{"id": "work", "name": "Work"}}]))
""",
                encoding="utf-8",
            )
            ardia.chmod(0o755)
        return fakebin, log

    def test_dump_returns_valid_json_with_expected_sections(self):
        data = json.loads(self._apply_ok("--dump").stdout)
        self.assertIn("values", data)
        sections = {entry["section"] for entry in data["values"]}
        for section in ("colors", "spacing", "rounding", "border", "opacity", "animation", "font", "theme"):
            self.assertIn(section, sections)
        themes = data["choices"]["theme.name"]
        self.assertGreaterEqual(len(themes), 8)
        for theme in themes:
            self.assertEqual(len(theme["palette"]), 7)
            self.assertTrue(theme["wallpaper"])

        fast = json.loads(self._apply_ok("--dump-values").stdout)
        self.assertEqual(fast["values"], data["values"])
        self.assertEqual(fast["accents"], data["choices"]["accents"])
        self.assertNotIn("choices", fast)

    def test_all_themes_define_full_color_palette(self):
        valid_accents = {"blue", "teal", "green", "yellow", "orange", "red", "pink", "purple", "slate"}
        wall_stems = {p.stem for p in (REPO / "home/.config/hypr/wallpapers").iterdir() if p.is_file()}
        required = set(self._read_toml()["colors"])
        seen_walls: set[str] = set()
        for path in sorted((self.cfg / "ui/themes").glob("*.toml")):
            parsed = _read_toml(path)
            self.assertTrue(parsed.get("name"), f"{path.name} missing name")
            wall = parsed.get("wallpaper")
            self.assertIn(wall, wall_stems, f"{path.name} wallpaper missing from repo")
            self.assertNotIn(wall, seen_walls, f"{path.name} shares wallpaper {wall!r} with another theme")
            seen_walls.add(wall)
            self.assertIn(parsed.get("accent"), valid_accents, f"{path.name} invalid GTK accent")
            missing = required - set(parsed.get("colors", {}))
            self.assertFalse(missing, f"{path.name} missing colors: {sorted(missing)}")

    def test_set_and_reset_roundtrip_updates_toml_and_before_json(self):
        self._apply_ok("--no-reload", "--set=spacing.gaps_in=12")
        self.assertEqual(self._read_toml()["spacing"]["gaps_in"], 12)

        before = self._read_json(self.state / "ui/before.json")
        self.assertIn("spacing.gaps_in", before)

        self._apply_ok("--no-reload", "--reset=spacing.gaps_in")
        self.assertEqual(self._read_toml()["spacing"]["gaps_in"], before["spacing.gaps_in"])

    def test_theme_switch_and_reset_all(self):
        self._apply_ok("--no-reload", "--set=theme.name=gruvbox")
        self.assertEqual(self._read_toml()["theme"]["name"], "gruvbox")
        self.assertEqual(self._read_json(self.cfg / "quickshell/ui.json")["theme"]["name"], "gruvbox")
        self.assertIn('local theme = "gruvbox"', (self.cfg / "nvim/after/plugin/ui.lua").read_text(encoding="utf-8"))

        self._apply_ok("--no-reload", "--reset-all")
        self.assertEqual(self._read_toml()["theme"]["name"], "github")
        self.assertIn('local theme = "github"', (self.cfg / "nvim/after/plugin/ui.lua").read_text(encoding="utf-8"))
        before_path = self.state / "ui/before.json"
        if before_path.exists():
            self.assertEqual(self._read_json(before_path), {})

    def test_reset_all_prunes_stale_keys_missing_from_ui_toml(self):
        self._apply_ok("--no-reload", "--set=spacing.gaps_in=14")
        before_path = self.state / "ui/before.json"
        before = self._read_json(before_path)
        orig_gaps = before["spacing.gaps_in"]
        before_path.write_text(json.dumps({"theme.mode": "dark", **before}), encoding="utf-8")

        self._apply_ok("--no-reload", "--reset-all")
        self.assertEqual(self._read_toml()["spacing"]["gaps_in"], orig_gaps)
        self.assertEqual(self._read_json(before_path), {})

    def test_rejects_unknown_flags_and_invalid_numbers(self):
        self.assertNotEqual(self.run_apply_ui("--no-such-flag").returncode, 0)
        self.assertNotEqual(self.run_apply_ui("--no-reload", "--set=opacity.active=nan").returncode, 0)
        self.assertNotEqual(self.run_apply_ui("--no-reload", "--set=spacing.gaps_in=abc").returncode, 0)

    def test_rejects_invalid_hex_color_without_corrupting_toml(self):
        orig = (self.cfg / "ui/ui.toml").read_text(encoding="utf-8")
        for bad in ("not_a_color", "#123", "#gggggg", "58a6ff"):
            r = self.run_apply_ui("--no-reload", f"--set=colors.accent_blue={bad}")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("invalid hex color", r.stderr)
        self.assertEqual((self.cfg / "ui/ui.toml").read_text(encoding="utf-8"), orig)

        self._apply_ok("--no-reload", "--set=colors.accent_blue= #112233 ")
        self.assertEqual(self._read_toml()["colors"]["accent_blue"], "#112233")

    def test_set_value_handles_backslashes(self):
        self._apply_ok("--no-reload", r"--set=font.family=Foo\1Bar")
        self.assertEqual(self._read_toml()["font"]["family"], r"Foo\1Bar")

    def test_theme_switch_replaces_symlinks_without_dirtying_target(self):
        repo_target = self.tmp / "repo_ui.toml"
        repo_target.write_text((self.cfg / "ui/ui.toml").read_text(encoding="utf-8"), encoding="utf-8")
        orig = repo_target.read_text(encoding="utf-8")
        (self.cfg / "ui/ui.toml").unlink()
        (self.cfg / "ui/ui.toml").symlink_to(repo_target)

        self._apply_ok("--no-reload", "--set=theme.name=nord")
        self.assertFalse((self.cfg / "ui/ui.toml").is_symlink())
        self.assertEqual(repo_target.read_text(encoding="utf-8"), orig)
        self.assertEqual(self._read_toml()["theme"]["name"], "nord")

    def test_preview_and_restore_leave_ui_toml_untouched(self):
        orig_toml = (self.cfg / "ui/ui.toml").read_text(encoding="utf-8")
        self._apply_ok("--no-reload", "--preview=kanagawa")
        self.assertEqual((self.cfg / "ui/ui.toml").read_text(encoding="utf-8"), orig_toml)
        self.assertIn('local theme = "kanagawa"', (self.cfg / "nvim/after/plugin/ui.lua").read_text(encoding="utf-8"))
        self.assertIn("background = #1f1f28", (self.cfg / "ghostty/ui.conf").read_text(encoding="utf-8"))

        self._apply_ok("--no-reload", "--preview-restore")
        self.assertIn('local theme = "github"', (self.cfg / "nvim/after/plugin/ui.lua").read_text(encoding="utf-8"))
        self.assertIn("background = #0d1117", (self.cfg / "ghostty/ui.conf").read_text(encoding="utf-8"))

    def test_edge_gaps_toggle_controls_effective_gaps_out(self):
        self._apply_ok("--no-reload", "--set=spacing.edge_gaps=false", "--set=spacing.gaps_out=20")
        self.assertEqual(self._read_json(self.cfg / "quickshell/ui.json")["derived"]["gaps_out"], 0)
        self.assertIn("gaps_out = 0,", (self.cfg / "hypr/ui.lua").read_text(encoding="utf-8"))

        self._apply_ok("--no-reload", "--set=spacing.edge_gaps=true")
        self.assertEqual(self._read_json(self.cfg / "quickshell/ui.json")["derived"]["gaps_out"], 20)
        self.assertIn("gaps_out = 20,", (self.cfg / "hypr/ui.lua").read_text(encoding="utf-8"))

    def test_apply_gtk_hides_hidden_files_in_gtk3_and_gtk4(self):
        apply_ui = load_module("apply_ui_unit", LIBEXEC_DIR / "apply-ui")
        cfg = self._read_toml()
        calls: list[tuple[list[str], str]] = []

        def fake_run(cmd, **kwargs):
            calls.append((cmd, kwargs.get("input", "")))
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        with mock.patch.object(apply_ui, "THEMES_DIR", self.cfg / "ui/themes"), mock.patch.object(
            apply_ui.subprocess, "run", side_effect=fake_run
        ):
            apply_ui.apply_gtk(cfg)

        self.assertEqual(len(calls), 1)
        cmd, blob = calls[0]
        self.assertEqual(cmd, ["dconf", "load", "/"])
        sections: dict[str, dict[str, str]] = {}
        current = None
        for line in blob.splitlines():
            if line.startswith("[") and line.endswith("]"):
                current = line[1:-1]
                sections[current] = {}
            elif "=" in line and current is not None:
                k, v = line.split("=", 1)
                sections[current][k] = v
        for schema in ("org/gtk/settings/file-chooser", "org/gtk/gtk4/settings/file-chooser"):
            self.assertEqual(sections[schema]["show-hidden"], "false")

    def test_ardia_sync_writes_theme_preserves_config_and_updates_profiles(self):
        fakebin, log = self._make_stub_bin(with_ardia=True)
        ardia_cfg_dir = self.cfg / "ardia" / "config"
        ardia_cfg_dir.mkdir(parents=True)
        (ardia_cfg_dir / "config.json").write_text(
            json.dumps({"sidebarSide": "right", "shortcuts": {"newTab": "ctrl+t"}}),
            encoding="utf-8",
        )
        self._apply_ok("--set=theme.name=gruvbox", env={**self.env, "PATH": str(fakebin)})

        theme = self._read_json(ardia_cfg_dir / "themes" / "hal.json")
        for invalid_role in ("surface", "ink", "border"):
            self.assertNotIn(invalid_role, theme["dark"])
        self.assertEqual(theme["dark"]["panel"], "#282828")
        self.assertEqual(theme["dark"]["popoverFill"], "#3c3836")
        self.assertEqual(theme["dark"]["accent"], "#83a598")
        self.assertEqual(theme["dark"]["textPrimary"], "#ebdbb2")
        self.assertEqual(theme["dark"]["panelBorder"], "#665c54")
        self.assertEqual(theme["dark"]["destructive"], "#fb4934")

        self.assertEqual(
            self._read_json(ardia_cfg_dir / "config.json"),
            {"sidebarSide": "right", "shortcuts": {"newTab": "ctrl+t"}, "theme": "hal"},
        )
        calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
        self.assertEqual(calls[0][:3], ["call", "profiles.list", "--json"])
        look_params = [json.loads(c[c.index("--params") + 1]) for c in calls[1:] if c[:2] == ["call", "profiles.setLook"]]
        self.assertEqual(
            look_params,
            [{"profile": "default", "theme": "#282828"}, {"profile": "work", "theme": "#282828"}],
        )

    def test_ardia_preview_and_restore_sync_and_respect_no_reload(self):
        fakebin, log = self._make_stub_bin(with_ardia=True)
        env = {**self.env, "PATH": str(fakebin)}

        self._apply_ok("--no-reload", "--set=theme.name=gruvbox", env=env)
        self.assertFalse(log.exists())
        self.assertFalse((self.cfg / "ardia").exists())

        self._apply_ok("--preview=nord", env=env)
        self.assertEqual(self._read_json(self.cfg / "ardia/config/themes/hal.json")["dark"]["accent"], "#88c0d0")

        self._apply_ok("--preview-restore", env=env)
        self.assertEqual(self._read_json(self.cfg / "ardia/config/themes/hal.json")["dark"]["accent"], "#83a598")

    def test_ardia_sync_noops_when_missing_and_preserves_malformed_config(self):
        fakebin_missing, _ = self._make_stub_bin(with_ardia=False)
        self._apply_ok("--set=theme.name=nord", env={**self.env, "PATH": str(fakebin_missing)})
        self.assertFalse((self.cfg / "ardia").exists())

        fakebin_ardia, _ = self._make_stub_bin(with_ardia=True)
        ardia_cfg_dir = self.cfg / "ardia" / "config"
        ardia_cfg_dir.mkdir(parents=True)
        (ardia_cfg_dir / "config.json").write_text("{broken json", encoding="utf-8")

        self._apply_ok("--set=theme.name=catppuccin", env={**self.env, "PATH": str(fakebin_ardia)})
        self.assertEqual((ardia_cfg_dir / "config.json").read_text(encoding="utf-8"), "{broken json")
        self.assertEqual(self._read_json(ardia_cfg_dir / "themes" / "hal.json")["dark"]["panel"], "#1e1e2e")

    def test_concurrent_apply_ui_preview_and_commit_serialize_cleanly(self):
        cmds = [f"--preview={name}" for name in ("nord", "gruvbox", "catppuccin")] + ["--set=theme.name=nord"]
        procs = [
            subprocess.Popen(
                [sys.executable, str(LIBEXEC_DIR / "apply-ui"), "--no-reload", flag],
                env=self.env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            for flag in cmds
        ]
        for p in procs:
            _, err = p.communicate(timeout=15)
            self.assertEqual(p.returncode, 0, err)
        # ui.json and ui.toml remain valid and uncorrupted under parallel preview + commit.
        self.assertEqual(self._read_json(self.cfg / "quickshell/ui.json")["theme"]["name"], "nord")
        self.assertEqual(self._read_toml()["theme"]["name"], "nord")

    def test_minor_tweaks_use_live_hypr_eval_and_structural_changes_reload(self):
        fakebin, _ = self._make_stub_bin(with_ardia=False)
        hypr_log = self.tmp / "hyprctl.log"
        (fakebin / "pgrep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (fakebin / "hyprctl").write_text(
            f"""#!/bin/sh
printf '%s\\n' "$*" >> {str(hypr_log)!r}
if [ "$1" = "eval" ] && [ "${{FAKE_EVAL_FAIL:-0}}" = "1" ]; then
    echo "error: failed"
fi
exit 0
""",
            encoding="utf-8",
        )
        (fakebin / "hyprctl").chmod(0o755)
        env = {**self.env, "PATH": str(fakebin)}

        # Minor look/spacing tweaks update live via hyprctl eval without wiping Focus dim via reload.
        self._apply_ok("--set=spacing.gaps_in=10", env=env)
        calls = hypr_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(calls, ['eval require("hyprland.look").apply_ui()'])

        # Structural workspace-rule toggle (fill_single) and bare apply-ui use full hyprctl reload.
        hypr_log.write_text("", encoding="utf-8")
        self._apply_ok("--set=spacing.fill_single=false", env=env)
        calls = hypr_log.read_text(encoding="utf-8").splitlines()
        self.assertIn("reload", calls)

        hypr_log.write_text("", encoding="utf-8")
        self._apply_ok(env=env)
        self.assertIn("reload", hypr_log.read_text(encoding="utf-8").splitlines())

        # Failed eval falls back cleanly to hyprctl reload.
        hypr_log.write_text("", encoding="utf-8")
        self._apply_ok("--set=rounding.window=8", env={**env, "FAKE_EVAL_FAIL": "1"})
        calls = hypr_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(calls[0], 'eval require("hyprland.look").apply_ui()')
        self.assertIn("reload", calls)

class TestApplyApps(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory(prefix="test-apply-apps-")
        self.addCleanup(td.cleanup)
        self.tmp = Path(td.name)
        self.cfg = self.tmp / "config"
        self.cfg.mkdir(parents=True)
        shutil.copytree(REPO / "home/.config/apps", self.cfg / "apps")
        patcher = mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": str(self.cfg)})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.apps = load_module("apply_apps_unit", LIBEXEC_DIR / "apply-apps")

    def _read_toml(self, rel: str = "apps/apps.toml") -> dict:
        return _read_toml(self.cfg / rel)

    def _read_json(self, rel: str = "apps/apps.json"):
        return _read_json(self.cfg / rel)

    def run_apply_apps(self, *args: str, data_dir: Path | None = None) -> subprocess.CompletedProcess[str]:
        env = {**os.environ, "XDG_CONFIG_HOME": str(self.cfg)}
        if data_dir is not None:
            env["XDG_DATA_HOME"] = str(data_dir)
        return subprocess.run(
            [sys.executable, str(LIBEXEC_DIR / "apply-apps"), *args],
            env=env,
            capture_output=True,
            text=True,
        )

    def _apply_ok(self, *args: str, data_dir: Path | None = None) -> subprocess.CompletedProcess[str]:
        r = self.run_apply_apps(*args, data_dir=data_dir)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r

    def test_save_and_load_choices_roundtrip(self):
        catalog = self._read_toml("apps/catalog.toml")
        choices = {
            "browser": catalog["browsers"][0]["id"],
            "special": [
                self.apps.special(catalog["category"][0], catalog["category"][0]["apps"][0], catalog["category"][0]["key"])
            ],
        }
        self.apps.save(choices)
        loaded = self.apps.load_choices(catalog)
        self.assertEqual(loaded["browser"], choices["browser"])
        self.assertEqual(len(loaded["special"]), 1)
        self.assertEqual(loaded["special"][0]["name"], choices["special"][0]["name"])

    def test_rendered_exes_reads_apps_json(self):
        catalog = self._read_toml("apps/catalog.toml")
        choices = {
            "browser": catalog["browsers"][0]["id"],
            "special": self.apps.standard(catalog) + [
                {"name": "music", "key": "S", "title": "Music", "app": "Spotify", "exec": "spotify", "class": "spotify", "app_icon": "spotify-client"},
            ],
        }
        self.apps.render(catalog, choices)
        exes = self.apps.rendered_exes()
        self.assertEqual(set(exes), {s["name"] for s in choices["special"]})
        self.assertTrue(all(isinstance(v, str) and v for v in exes.values()))
        by_name = {s["name"]: s for s in self._read_json()["specials"]}
        self.assertEqual(by_name["music"]["icon"], "")
        self.assertEqual(by_name["music"]["appIcon"], "spotify-client")
        self.assertIn("application/pdf=", (self.cfg / "hyprland-mimeapps.list").read_text(encoding="utf-8"))

    def test_render_preserves_user_pdf_default_in_mimeapps(self):
        catalog = self._read_toml("apps/catalog.toml")
        choices = {"browser": catalog["browsers"][0]["id"], "special": self.apps.standard(catalog)}
        (self.cfg / "mimeapps.list").write_text(
            "[Default Applications]\napplication/pdf=org.kde.okular.desktop\n",
            encoding="utf-8",
        )
        self.apps.render(catalog, choices)
        hypr_mime = (self.cfg / "hyprland-mimeapps.list").read_text(encoding="utf-8")
        self.assertNotIn("application/pdf=", hypr_mime)
        self.assertIn("text/html=", hypr_mime)

    def test_terminal_special_starts_in_its_dir_only_when_it_exists(self):
        there = {"name": "ai", "key": "A", "title": "AI", "app": "Agent", "term": "agent", "dir": str(self.tmp)}
        self.assertEqual(self.apps.hypr_special(there)["exe"], f"ghostty +new-window --working-directory={self.tmp} -e agent")
        gone = {**there, "dir": str(self.tmp / "missing")}
        self.assertEqual(self.apps.hypr_special(gone)["exe"], "ghostty +new-window -e agent")

    def test_load_choices_skips_legacy_url_entries(self):
        catalog = self._read_toml("apps/catalog.toml")
        self.apps.save(
            {
                "browser": "ardia",
                "special": [
                    {"name": "messages", "key": "W", "title": "Messages", "app": "WhatsApp", "url": "https://web.whatsapp.com"},
                    {"name": "music", "key": "S", "title": "Music", "app": "Spotify", "exec": "spotify"},
                ],
            }
        )
        loaded = self.apps.load_choices(catalog)
        self.assertEqual([s["name"] for s in loaded["special"]], ["music"])

    def test_desktop_entry_handles_leading_comments_and_empty_command(self):
        data_dir = self.tmp / "data"
        apps_dir = data_dir / "applications"
        apps_dir.mkdir(parents=True)
        (apps_dir / "sample-app.desktop").write_text(
            "# leading comment\n[Desktop Entry]\nName=Sample\nExec=/usr/bin/sample-app %u\nIcon=sample-icon\nStartupWMClass=SampleClass\n",
            encoding="utf-8",
        )
        with mock.patch.dict(os.environ, {"XDG_DATA_HOME": str(data_dir)}):
            self.assertEqual(self.apps.desktop_entry(""), {})
            found = self.apps.desktop_entry("sample-app")
            self.assertEqual(found["desktop"], "sample-app")
            self.assertEqual(found["app_icon"], "sample-icon")
            self.assertEqual(found["class"], "SampleClass")
            self.assertEqual(
                self.apps.clean_desktop_exec(
                    "/usr/bin/flatpak run --branch=stable --command=foo --file-forwarding org.example.Foo @@u %U @@"
                ),
                "/usr/bin/flatpak run --branch=stable --command=foo org.example.Foo",
            )
            self.assertEqual(self.apps.clean_desktop_exec("app --url=%u --flag 100%%"), "app --flag 100%")

    def test_cli_add_rebind_switch_app_and_remove_preserves_browser_and_custom_specials(self):
        # Seed apps.toml with a non-default browser and a custom hand-written special.
        self.apps.save(
            {
                "browser": "firefox",
                "special": [
                    {"name": "calendar", "key": "C", "title": "Calendar", "app": "Google Calendar", "exec": "gcal-pwa", "app_icon": "gcal"},
                    {"name": "scratch", "key": "Z", "title": "Scratch", "app": "MyTool", "exec": "mytool", "class": "MyTool", "icon": "terminal"},
                ],
            }
        )

        # --dump reports configured specials (including fixed activity), free keys, and unadded catalog presets.
        dump = json.loads(self._apply_ok("--dump").stdout)
        self.assertEqual(dump["browser"], "firefox")
        by_name = {s["name"]: s for s in dump["specials"]}
        self.assertEqual(by_name["calendar"]["key"], "C")
        self.assertFalse(by_name["calendar"]["fixed"])
        self.assertTrue(by_name["activity"]["fixed"])
        for taken in ("C", "Z", "R", "B"):  # configured, custom, fixed activity, reserved browser
            self.assertNotIn(taken, dump["freeKeys"])
        avail_ids = {c["id"] for c in dump["available"]}
        self.assertIn("files", avail_ids)
        self.assertNotIn("calendar", avail_ids)
        self.assertNotIn("activity", avail_ids)

        # --add-special adds a catalog preset with explicit app and default free key.
        self._apply_ok("--no-reload", "--add-special", "files", "--app", "Yazi")
        toml_after_add = self._read_toml()
        self.assertEqual(toml_after_add["browser"], "firefox")
        names_after_add = {s["name"]: s for s in toml_after_add["special"]}
        self.assertEqual(names_after_add["files"]["app"], "Yazi")
        self.assertEqual(names_after_add["files"]["key"], "F")
        self.assertEqual(names_after_add["scratch"]["exec"], "mytool")

        # --set-key rebinds lowercase input to uppercase and re-renders apps.lua + apps.json.
        self._apply_ok("--no-reload", "--set-key", "files", "u")
        json_by_name = {s["name"]: s for s in self._read_json()["specials"]}
        self.assertEqual(json_by_name["files"]["key"], "U")
        self.assertIn('key = "U"', (self.cfg / "apps/apps.lua").read_text(encoding="utf-8"))
        if shutil.which("luac"):
            self.assertEqual(subprocess.run(["luac", "-p", str(self.cfg / "apps/apps.lua")], capture_output=True).returncode, 0)

        # --set-app switches a category's app while keeping its custom key.
        self._apply_ok("--no-reload", "--set-app", "files", "Nautilus")
        files_entry = next(s for s in self._read_toml()["special"] if s["name"] == "files")
        self.assertEqual(files_entry["app"], "Nautilus")
        self.assertEqual(files_entry["key"], "U")

        # --remove-special drops only the target while preserving browser and remaining specials.
        self._apply_ok("--no-reload", "--remove-special", "files")
        toml_after_rm = self._read_toml()
        self.assertEqual(toml_after_rm["browser"], "firefox")
        self.assertEqual([s["name"] for s in toml_after_rm["special"]], ["calendar", "scratch"])
        self.assertNotIn("files", {s["name"] for s in self._read_json()["specials"]})

    def test_ensure_chromium_compositing_injects_flag_once(self):
        fn = self.apps.ensure_chromium_compositing
        wa = "ardia --ozone-platform=wayland --app=https://web.whatsapp.com"
        once = fn(wa)
        self.assertIn("--enable-prefer-compositing-to-lcd-text", once)
        self.assertEqual(fn(once), once)
        self.assertEqual(fn("/usr/lib/ardia/ardia --app=https://example.com").count("--enable-prefer-compositing-to-lcd-text"), 1)
        self.assertEqual(fn("firefox https://example.com"), "firefox https://example.com")

    def test_cli_validation_rejects_duplicate_reserved_fixed_and_unknown_inputs(self):
        self.apps.save(
            {
                "browser": "ardia",
                "special": [
                    {"name": "calendar", "key": "C", "title": "Calendar", "app": "Google Calendar", "exec": "gcal-pwa"},
                    {"name": "mail", "key": "E", "title": "Mail", "app": "Gmail", "exec": "gmail-pwa"},
                ],
            }
        )
        orig_toml = (self.cfg / "apps/apps.toml").read_text(encoding="utf-8")

        for bad_args in (
            ("--no-reload", "--set-key", "calendar", "E"),       # duplicate key
            ("--no-reload", "--set-key", "calendar", "B"),       # reserved key
            ("--no-reload", "--set-key", "calendar", "R"),       # fixed category key
            ("--no-reload", "--set-key", "calendar", "1"),       # non-letter
            ("--no-reload", "--set-key", "activity", "T"),       # fixed special
            ("--no-reload", "--set-key", "missing", "T"),        # unknown special
            ("--no-reload", "--add-special", "calendar"),        # duplicate name
            ("--no-reload", "--add-special", "activity"),        # fixed category
            ("--no-reload", "--add-special", "nonexistent"),     # unknown category
            ("--no-reload", "--add-special", "tasks", "--key", "C"),  # duplicate explicit key
            ("--no-reload", "--add-special", "tasks", "--app", "NoSuchApp"),
            ("--no-reload", "--remove-special", "activity"),     # fixed special
            ("--no-reload", "--remove-special", "nonexistent"),  # unknown special
            ("--no-reload", "--app", "Linear"),                  # --app without --add-special
        ):
            r = self.run_apply_apps(*bad_args)
            self.assertNotEqual(r.returncode, 0, f"expected failure for {bad_args}")
            self.assertEqual((self.cfg / "apps/apps.toml").read_text(encoding="utf-8"), orig_toml)

    def test_add_special_falls_back_to_free_key_when_catalog_default_taken_and_writes_atomically(self):
        # Occupy Files' default key "F" with calendar, and symlink apps.toml to verify symlink replacement.
        repo_target = self.tmp / "orig_apps.toml"
        repo_target.write_text(
            'browser = "ardia"\n\n[[special]]\nname = "calendar"\nkey = "F"\ntitle = "Calendar"\napp = "Google Calendar"\nexec = "gcal-pwa"\n',
            encoding="utf-8",
        )
        orig = repo_target.read_text(encoding="utf-8")
        (self.cfg / "apps/apps.toml").symlink_to(repo_target)

        self._apply_ok("--no-reload", "--add-special", "files")
        self.assertFalse((self.cfg / "apps/apps.toml").is_symlink())
        self.assertEqual(repo_target.read_text(encoding="utf-8"), orig)
        files_entry = next(s for s in self._read_toml()["special"] if s["name"] == "files")
        self.assertNotEqual(files_entry["key"], "F")
        self.assertRegex(files_entry["key"], r"^[A-Z]$")

    def test_add_desktop_pins_installed_app_or_pwa_with_native_icon(self):
        data_dir = self.tmp / "data"
        apps_dir = data_dir / "applications"
        apps_dir.mkdir(parents=True)
        (apps_dir / "pwa-linear.desktop").write_text(
            "[Desktop Entry]\nName=Linear\nExec=ardia --app=https://linear.app %U\nIcon=linear-pwa\nStartupWMClass=chrome-linear.app__-Default\n",
            encoding="utf-8",
        )
        self.apps.save({"browser": "ardia", "special": []})
        self._apply_ok("--no-reload", "--add-desktop", "pwa-linear", data_dir=data_dir)
        added = next(s for s in self._read_toml()["special"] if s["name"] == "linear")
        self.assertEqual(added["desktop"], "pwa-linear")
        self.assertEqual(added["app_icon"], "linear-pwa")
        self.assertEqual(added["exec"], "ardia --app=https://linear.app")
        self.assertIn("chrome-linear", added["class"])
        # Duplicate pin is rejected cleanly.
        self.assertNotEqual(self.run_apply_apps("--no-reload", "--add-desktop", "pwa-linear", data_dir=data_dir).returncode, 0)

    def test_add_desktop_converts_chromium_app_id_pwa_to_chromeless_app_url(self):
        data_dir = self.tmp / "data"
        apps_dir = data_dir / "applications"
        apps_dir.mkdir(parents=True)
        prof_dir = self.tmp / "chromium"
        ldb_dir = prof_dir / "Default/Sync Data/LevelDB"
        ldb_dir.mkdir(parents=True)
        app_id = "agimnkijcaahngcdmfeangaknmldooml"
        (ldb_dir / "000001.log").write_bytes(
            b"\x00\x01web_apps-dt-" + app_id.encode() + b"\x8c\x19\n%https://www.youtube.com/?feature=ytca\x12\x07YouTube"
        )
        (apps_dir / f"chrome-{app_id}-Default.desktop").write_text(
            f"[Desktop Entry]\nName=YouTube\n"
            f"Exec=/usr/lib/ardia/ardia --user-data-dir={prof_dir} --profile-directory=Default --app-id={app_id}\n"
            f"Icon=/tmp/yt.png\nStartupWMClass=chrome-{app_id}-Default\n",
            encoding="utf-8",
        )
        # Also test action-URL fallback when LevelDB has no record.
        other_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        (apps_dir / f"chrome-{other_id}-Default.desktop").write_text(
            f"[Desktop Entry]\nName=FallbackApp\n"
            f"Exec=/usr/lib/ardia/ardia --user-data-dir={prof_dir} --profile-directory=Default --app-id={other_id}\n"
            f"Icon=/tmp/fb.png\nStartupWMClass=chrome-{other_id}-Default\n\n"
            f"[Desktop Action Home]\nName=Home\n"
            f'Exec=/usr/lib/ardia/ardia "--app-launch-url-for-shortcuts-menu-item=https://app.example.com/inbox"\n',
            encoding="utf-8",
        )
        self.apps.save({"browser": "ardia", "special": []})
        self._apply_ok("--no-reload", "--add-desktop", f"chrome-{app_id}-Default", data_dir=data_dir)
        yt = next(s for s in self._read_toml()["special"] if s["name"] == "youtube")
        self.assertIn("--app=https://www.youtube.com/?feature=ytca", yt["exec"])
        self.assertIn("--ozone-platform=wayland", yt["exec"])
        self.assertNotIn("--app-id=", yt["exec"])
        self.assertEqual(yt["class"], r"chrome-www\.youtube\.com__-Default")
        self.assertEqual(yt["app_icon"], "/tmp/yt.png")

        self._apply_ok("--no-reload", "--add-desktop", f"chrome-{other_id}-Default", data_dir=data_dir)
        fb = next(s for s in self._read_toml()["special"] if s["name"] == "fallbackapp")
        self.assertIn("--app=https://app.example.com/", fb["exec"])
        self.assertEqual(fb["class"], r"chrome-app\.example\.com__-Default")


def require_or_skip(test: unittest.TestCase, reason: str) -> None:
    if os.environ.get("HAL_REQUIRE_ALL_TOOLS") == "1":
        test.fail(f"required by HAL_REQUIRE_ALL_TOOLS=1: {reason}")
    test.skipTest(reason)


def _mcp_python(test: unittest.TestCase) -> Path:
    mcp_py = Path(
        os.environ.get("HAL_MCP_PYTHON")
        or (Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share") / "hal/mcp-venv/bin/python")
    )
    if not mcp_py.is_file():
        require_or_skip(test, "FastMCP venv not installed in this environment")
    return mcp_py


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

    def test_v4l2_discovery_filters_metadata_and_resolves_auto_and_phone_cameras(self):
        cam = load_gi_module(
            self, "webcam_overlay", LIB_DIR / "webcam-overlay.py", "GTK4/GStreamer bindings not available"
        )
        import struct

        def cap_bytes(driver: str, card: str, caps: int, dev_caps: int) -> bytes:
            return struct.pack(
                "16s32s32sIII12s",
                driver.encode()[:15],
                card.encode()[:31],
                b"usb-0",
                1,
                caps,
                dev_caps,
                b"",
            )

        with tempfile.TemporaryDirectory(prefix="test-v4l2-") as td:
            dev_root = Path(td)
            for name in ("video0", "video1", "video2", "video10"):
                (dev_root / name).touch()
            caps_map = {
                str(dev_root / "video0"): cap_bytes("uvcvideo", "Integrated Camera: Integrated C", 0x84A00001, 0x04200001),
                str(dev_root / "video1"): cap_bytes("uvcvideo", "Integrated Camera: Integrated C", 0x84A00001, 0x04A00000),
                str(dev_root / "video2"): cap_bytes("uvcvideo", "USB Webcam", 0x84A00001, 0x04200001),
                str(dev_root / "video10"): cap_bytes("v4l2 loopback", "Phone Camera", 0x85200002, 0x05200002),
            }
            fd_to_path: dict[int, str] = {}

            def fake_open(path: str, _flags: int) -> int:
                fd = 100 + len(fd_to_path)
                fd_to_path[fd] = path
                return fd

            def fake_ioctl(fd: int, _req: int, buf: bytearray) -> int:
                buf[:104] = caps_map[fd_to_path[fd]]
                return 0

            with mock.patch.object(cam.os, "open", side_effect=fake_open), \
                 mock.patch.object(cam.os, "close"), \
                 mock.patch.object(cam.fcntl, "ioctl", side_effect=fake_ioctl):
                found = cam.list_cameras(dev_root)

            self.assertEqual(
                found,
                [
                    {"device": str(dev_root / "video0"), "name": "Integrated Camera", "ready": True, "virtual": False},
                    {"device": str(dev_root / "video2"), "name": "USB Webcam", "ready": True, "virtual": False},
                    {"device": str(dev_root / "video10"), "name": "Phone Camera", "ready": False, "virtual": True},
                ],
            )
            self.assertEqual(cam.resolve_camera("auto", found), (str(dev_root / "video0"), ""))
            self.assertEqual(cam.resolve_camera(str(dev_root / "video2"), found), (str(dev_root / "video2"), ""))
            dev, err = cam.resolve_camera(str(dev_root / "video10"), found)
            self.assertIsNone(dev)
            self.assertIn("not streaming", err)
            dev, err = cam.resolve_camera("/dev/video99", found)
            self.assertIsNone(dev)
            self.assertIn("not available", err)
            # Active phone loopback is selectable directly and via auto when no other camera is ready.
            active_phone = [{"device": "/dev/video10", "name": "Phone Camera", "ready": True, "virtual": True}]
            self.assertEqual(cam.resolve_camera("/dev/video10", active_phone), ("/dev/video10", ""))
            self.assertEqual(cam.resolve_camera("auto", active_phone), ("/dev/video10", ""))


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
            (["help", "battery-care"], "Usage: hal mode"),
            (["help", "record"], "Usage: hal mode"),
            (["help", "audio"], "Aliases: a"),
            (["help", "update"], "Usage: hal update"),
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
        self.assertTrue({"window", "workspace", "panel", "mode", "audio", "mcp", "update", "clean", "lock", "help"} <= cmd_names)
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
        proc = subprocess.run([str(mcp_py), "-B", "-c", probe, str(HAL_LIB_DIR)], capture_output=True, text=True)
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
                "from hal import ipc, mcp_server, shell; "
                "p1 = mock.patch.object(shell, 'op_panel', return_value={'active': 'launcher'}); "
                "p2 = mock.patch.object(ipc, 'hypr_socket_query', return_value=None); "
                "p1.start(); p2.start(); mcp_server.run_mcp_stdio()"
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
                assert proc.stdin and proc.stdout

                def send(msg: dict) -> None:
                    proc.stdin.write(json.dumps(msg) + "\n")
                    proc.stdin.flush()

                def recv_until_id(req_id: int) -> tuple[dict, list[dict]]:
                    notifs: list[dict] = []
                    while True:
                        line = proc.stdout.readline()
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

                # Inject a new live error into errors.jsonl.
                live_ev = {"fingerprint": "live1", "source": "quickshell", "severity": "error", "location": "Bar.qml:77", "message": "TypeError: undefined"}
                with log_path.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(live_ev) + "\n")

                # Call 2: alerts automatically surfaced in tool response AND MCP log notification.
                send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "hal_panel", "arguments": {"action": "close"}}})
                r2, n2 = recv_until_id(3)
                p2 = json.loads(r2["result"]["content"][0]["text"])
                self.assertEqual(p2["active"], "launcher")
                self.assertEqual(len(p2["alerts"]), 1)
                self.assertEqual(p2["alerts"][0]["location"], "Bar.qml:77")
                self.assertTrue(any(n.get("method") == "notifications/message" and n["params"]["level"] == "error" for n in n2), n2)

                # Call 3 (no new errors): alerts omitted again.
                send({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "hal_panel", "arguments": {"action": "status"}}})
                r3, n3 = recv_until_id(4)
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

                # 2. Warnings are ignored (zero spam); errors trigger one-shot systemMessage injection.
                warn_ev = {"fingerprint": "w1", "source": "quickshell", "severity": "warn", "location": "Bar.qml:2", "message": "minor"}
                with log_path.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(warn_ev) + "\n")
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

    def test_peek_parse_ppm_handles_comments_and_rejects_truncated(self):
        peek = load_module("sandbox_peek", LIB_DIR / "sandbox-peek.py")
        rgb = bytes(range(18))
        raw = b"P6\n# generated by grim\n3 2\n255\n" + rgb
        self.assertEqual(peek.parse_ppm(raw), (3, 2, rgb))
        for bad in (b"P3\n1 1\n255\n0 0 0", b"P6\n2 2\n255\n123", b"P6\n0 2\n255\n"):
            with self.assertRaises(ValueError):
                peek.parse_ppm(bad)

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

    def test_peek_load_theme_bg_reads_snake_case_bg_deep(self):
        peek = load_module("sandbox_peek", LIB_DIR / "sandbox-peek.py")
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "quickshell"
            cfg.mkdir(parents=True)
            (cfg / "ui.json").write_text(json.dumps({"colors": {"bg_deep": "#1e1f29"}}), encoding="utf-8")
            with mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": tmp}):
                self.assertEqual(peek._load_theme_bg(), "#1e1f29")
            (cfg / "ui.json").write_text(json.dumps({"colors": {"bgDeep": "#282a36"}}), encoding="utf-8")
            with mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": tmp}):
                self.assertEqual(peek._load_theme_bg(), "#282a36")

    def test_peek_close_request_stops_live_sandbox_and_pid_check_guards_comm(self):
        peek = load_module("sandbox_peek", LIB_DIR / "sandbox-peek.py")
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "hal_sandbox"
            state_path.write_text(json.dumps({"hyprlandPid": 4242}), encoding="utf-8")
            app = peek.SandboxPeekApp(state_path)
            spawned: list[list[str]] = []
            with (
                mock.patch.object(peek, "_is_hyprland_alive", return_value=True),
                mock.patch.object(peek.subprocess, "Popen", side_effect=lambda cmd, **_kw: spawned.append(cmd)),
            ):
                self.assertFalse(app._on_close_request(None))
            self.assertTrue(app.stop_event.is_set())
            self.assertEqual(len(spawned), 1)
            self.assertEqual(spawned[0][-2:], ["sandbox", "stop"])

        # PID reuse guard: is_pid_alive rejects recycled PIDs whose comm does not match.
        with mock.patch.object(self.sb.ipc, "read_proc_stat", return_value=("bash", "S")):
            self.assertFalse(self.sb.is_pid_alive(9999, self.sb._PEEK_COMMS))
            self.assertFalse(self.sb.is_pid_alive(9999, self.sb._QS_COMMS))
        with mock.patch.object(self.sb.ipc, "read_proc_stat", return_value=("quickshell", "S")):
            self.assertTrue(self.sb.is_pid_alive(9999, self.sb._QS_COMMS))

    def test_smoke_sandbox_opens_panels_checks_health_and_stops(self):
        fake_state = self.sb.SandboxState(
            hyprland_pid=111, quickshell_pid=222, dbus_pid=333, peek_pid=None,
            wayland_display="wayland-1", hyprland_signature="sig", runtime_dir="/tmp/r",
            root="/tmp/sb", repo="/tmp/repo", monitors=["HEADLESS-1:1920x1080@60@1"],
            started_at=0.0, env={"HAL_SANDBOX": "1"},
        )
        stopped: list[bool] = []
        with (
            mock.patch.object(self.sb, "read_state", return_value=None),
            mock.patch.object(self.sb, "_start_sandbox"),
            mock.patch.object(self.sb, "_require_live_state", return_value=fake_state),
            mock.patch.object(self.sb, "_smoke_panels", return_value=["launcher", "actions"]),
            mock.patch.object(self.sb, "_smoke_notifications", return_value=True),
            mock.patch.object(self.sb, "_smoke_hal_json", return_value={"healthy": True, "runtimeErrors": {"errors": 0, "warnings": 0}}),
            mock.patch.object(self.sb, "_stop_sandbox", side_effect=lambda: stopped.append(True)),
        ):
            res, rc = self.sb.op_sandbox(["smoke", "--repo", "/tmp/repo"])
        self.assertIsNone(rc)
        self.assertTrue(res["ok"])
        self.assertEqual(res["panelsChecked"], 2)
        self.assertEqual(stopped, [True])

    def test_detect_repo_defaults_to_repo_root(self):
        self.assertEqual(self.sb._detect_repo(None), REPO)

    def test_prewarm_peek_spawns_hidden_viewer_and_updates_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            rt = Path(tmp) / "run"
            root = Path(tmp) / "sb"
            (root / "logs").mkdir(parents=True)
            rt.mkdir(parents=True)
            st = self.sb.SandboxState(
                hyprland_pid=111, quickshell_pid=222, dbus_pid=333, peek_pid=None,
                wayland_display="wayland-1", hyprland_signature="sig", runtime_dir=str(rt),
                root=str(root), repo=str(REPO), monitors=["HEADLESS-1:1920x1080@60@1"],
                started_at=0.0, env={"HAL_SANDBOX": "1"},
            )
            fake_proc = mock.Mock(pid=9876)
            with (
                mock.patch.object(self.sb, "_resolve_host_hypr_env", return_value={"HYPRLAND_INSTANCE_SIGNATURE": "host"}),
                mock.patch.object(self.sb, "_spawn_logged", return_value=fake_proc) as spawn_mock,
            ):
                updated = self.sb._prewarm_peek(st, rt)
            self.assertEqual(updated.peek_pid, 9876)
            self.assertEqual(self.sb.read_state(rt).peek_pid, 9876)
            self.assertTrue(any("sandbox-peek.py" in arg for arg in spawn_mock.call_args.args[0]))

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

    def test_audio_spectrum_separates_bass_and_treble_sine_waves(self):
        import array
        import math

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

    def test_inbox_file_fallback_hook_forwarding_and_failure_backup(self):
        from hal import cli, inbox

        with tempfile.TemporaryDirectory(prefix="test-inbox-") as td:
            root = Path(td)
            cfg, state, md = root / "cfg", root / "state", root / "Inbox.md"
            env = {"XDG_CONFIG_HOME": str(cfg), "XDG_STATE_HOME": str(state), "HAL_INBOX_FILE": str(md), "HAL_CAPTURE_HOOK": ""}
            with mock.patch.dict(os.environ, env):
                st = inbox.op_inbox("status")
                self.assertEqual(st["mode"], "file")
                res = inbox.op_inbox("add", "buy DisplayPort\ncable")
                self.assertEqual(res["mode"], "file")
                self.assertIn("- [ ] ", md.read_text(encoding="utf-8"))
                self.assertIn("buy DisplayPort cable", md.read_text(encoding="utf-8"))
                self.assertEqual(len(inbox.op_inbox("list")["items"]), 1)

                with self.assertRaises(inbox.HalError):
                    inbox.op_inbox("add", "   ")

                hook = cfg / "hal/capture-hook"
                hook.parent.mkdir(parents=True, exist_ok=True)
                captured = root / "hook.out"
                hook.write_text(f"#!/usr/bin/env sh\ncat > '{captured}'\necho ok-id-42\n", encoding="utf-8")
                hook.chmod(0o755)

                st_hook = inbox.op_inbox("status")
                self.assertEqual(st_hook["mode"], "hook")
                res_hook = inbox.op_inbox("add", "pay internet bill")
                self.assertEqual((res_hook["mode"], res_hook["output"]), ("hook", "ok-id-42"))
                self.assertEqual(captured.read_text(encoding="utf-8").strip(), "pay internet bill")

                # Failing hook preserves the thought in inbox-failed.md and raises loudly.
                hook.write_text("#!/usr/bin/env sh\necho 'api timeout' >&2\nexit 1\n", encoding="utf-8")
                with self.assertRaises(inbox.HalError) as ctx:
                    inbox.op_inbox("add", "never lose this thought")
                self.assertIn("api timeout", str(ctx.exception))
                self.assertIn("never lose this thought", (state / "hal/inbox-failed.md").read_text(encoding="utf-8"))

                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    rc = cli.main(["inbox", "status", "--json"])
                self.assertEqual(rc, 0)
                self.assertEqual(json.loads(buf.getvalue())["mode"], "hook")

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


if __name__ == "__main__":
    unittest.main()
