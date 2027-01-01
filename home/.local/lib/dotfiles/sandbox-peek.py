#!/usr/bin/env python3
"""Read-only GTK4 live peek viewer for the running HAL agent sandbox.

Streams frames from the sandbox's headless Wayland display via `grim -t ppm -` only while
`special:sandbox` is visible on the host compositor (0% CPU when hidden), and exits
automatically when the sandbox stops.
"""

from __future__ import annotations

import argparse
import contextlib
import importlib
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any

import gi

_gi_mods = (("Gdk", "4.0"), ("Gio", "2.0"), ("GLib", "2.0"), ("GLibUnix", "2.0"), ("Gtk", "4.0"))
for _mod, _ver in _gi_mods:
    gi.require_version(_mod, _ver)

Gdk, Gio, GLib, GLibUnix, Gtk = (importlib.import_module(f"gi.repository.{m}") for m, _ in _gi_mods)

APP_ID = "hal.sandbox.peek"
WINDOW_TITLE = "Agent Sandbox"
SPECIAL_FULL = "special:sandbox"
FRAME_INTERVAL_SEC = 0.08
IDLE_POLL_SEC = 0.8
_SANDBOX_ENV_KEYS = (
    ("runtimeDir", "XDG_RUNTIME_DIR"),
    ("waylandDisplay", "WAYLAND_DISPLAY"),
    ("hyprlandSignature", "HYPRLAND_INSTANCE_SIGNATURE"),
)


_PPM_TOKEN_RE = re.compile(rb"(?:[ \t\r\n]+|#[^\n]*\n)*([^\s#]+)")


def parse_ppm(data: bytes) -> tuple[int, int, bytes]:
    """Parse a binary P6 PPM image buffer into (width, height, rgb_bytes)."""
    pos, tokens = 0, []
    for _ in range(4):
        m = _PPM_TOKEN_RE.match(data, pos)
        if m is None:
            raise ValueError("truncated PPM header")
        tokens.append(m.group(1))
        pos = m.end()
    if tokens[0] != b"P6":
        raise ValueError(f"unsupported PPM magic: {tokens[0]!r}")
    width, height, maxval = int(tokens[1]), int(tokens[2]), int(tokens[3])
    if width <= 0 or height <= 0 or maxval != 255:
        raise ValueError(f"invalid PPM dimensions/maxval: {width}x{height} ({maxval})")
    if pos >= len(data) or data[pos] not in b" \t\r\n":
        raise ValueError("missing whitespace after PPM header")
    pixel_start, expected = pos + 1, width * height * 3
    if len(data) - pixel_start < expected:
        raise ValueError("truncated PPM pixel payload")
    return width, height, data[pixel_start : pixel_start + expected]


def _is_hyprland_alive(pid: int) -> bool:
    if pid <= 1:
        return False
    try:
        stat = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return False
    start, end = stat.find("("), stat.rfind(")")
    return start >= 0 and end > start and stat[start + 1 : end] == "Hyprland" and not stat[end + 2 :].lstrip().startswith("Z")


def _load_theme_bg() -> str:
    cfg = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "quickshell/ui.json"
    with contextlib.suppress(OSError, ValueError):
        colors = json.loads(cfg.read_text(encoding="utf-8")).get("colors") or {}
        color = str(colors.get("bg_deep") or colors.get("bgDeep") or "")
        if color.startswith("#") and len(color) in {4, 7}:
            return color
    return "#0d1117"


def _query_special_visible() -> bool:
    try:
        res = subprocess.run(["hyprctl", "monitors", "-j"], capture_output=True, timeout=2.0, check=False)
        if res.returncode != 0:
            return True
        mons = json.loads(res.stdout.decode(errors="replace"))
        return any((m.get("specialWorkspace") or {}).get("name") == SPECIAL_FULL for m in mons if isinstance(m, dict))
    except (OSError, ValueError, subprocess.SubprocessError):
        return True


def _host_socket2_path() -> Path | None:
    rt, sig = os.environ.get("XDG_RUNTIME_DIR", ""), os.environ.get("HYPRLAND_INSTANCE_SIGNATURE", "")
    if not rt or not sig:
        return None
    sock = Path(rt) / "hypr" / sig / ".socket2.sock"
    return sock if sock.is_socket() else None


class SandboxPeekApp(Gtk.Application):
    def __init__(self, state_path: Path) -> None:
        super().__init__(application_id=APP_ID, flags=Gio.ApplicationFlags.NON_UNIQUE)
        self.state_path = state_path
        self.state = self._read_state()
        self.sandbox_pid = int(self.state.get("hyprlandPid") or self.state.get("pid") or 0)
        self.sandbox_env = self._build_sandbox_env()
        self.picture: Gtk.Picture | None = None
        self.placeholder: Gtk.Label | None = None
        self.stop_event = threading.Event()
        self.visible_event = threading.Event()
        self.frame_lock = threading.Lock()
        self.pending_frame: tuple[int, int, bytes] | None = None
        self.frame_scheduled = False

    def _read_state(self) -> dict[str, Any]:
        with contextlib.suppress(OSError, ValueError):
            data = json.loads(self.state_path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        return {}

    def _build_sandbox_env(self) -> dict[str, str]:
        return {
            **os.environ,
            **{env_k: str(self.state[k]) for k, env_k in _SANDBOX_ENV_KEYS if self.state.get(k)},
        }

    def _apply_pending_frame(self) -> bool:
        with self.frame_lock:
            frame, self.pending_frame, self.frame_scheduled = self.pending_frame, None, False
        if frame is None or self.picture is None:
            return False
        width, height, rgb = frame
        self.picture.set_paintable(
            Gdk.MemoryTexture.new(width, height, Gdk.MemoryFormat.R8G8B8, GLib.Bytes.new(rgb), width * 3)
        )
        if self.placeholder is not None and self.placeholder.get_visible():
            self.placeholder.set_visible(False)
        return False

    def _capture_loop(self) -> None:
        # Grab one initial frame immediately so pre-warmed peek displays live pixels on first open.
        if self.state_path.is_file() and _is_hyprland_alive(self.sandbox_pid):
            self._capture_once()
        while not self.stop_event.is_set():
            if not self.state_path.is_file() or not _is_hyprland_alive(self.sandbox_pid):
                GLib.idle_add(self.quit)
                return
            if not self.visible_event.wait(timeout=IDLE_POLL_SEC):
                continue
            t0 = time.monotonic()
            self._capture_once()
            if (remaining := FRAME_INTERVAL_SEC - (time.monotonic() - t0)) > 0:
                self.stop_event.wait(timeout=remaining)

    def _capture_once(self) -> None:
        try:
            proc = subprocess.run(
                ["grim", "-t", "ppm", "-"], env=self.sandbox_env, capture_output=True, timeout=2.0, check=False
            )
            if proc.returncode != 0 or not proc.stdout:
                return
            parsed = parse_ppm(proc.stdout)
        except (OSError, ValueError, subprocess.SubprocessError):
            return
        with self.frame_lock:
            self.pending_frame = parsed
            if not self.frame_scheduled:
                self.frame_scheduled = True
                GLib.idle_add(self._apply_pending_frame)

    def _visibility_loop(self) -> None:
        if (sock_path := _host_socket2_path()) is None:
            return
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            try:
                sock.settimeout(1.0)
                sock.connect(str(sock_path))
            except OSError:
                return
            # Query initial visibility after subscribing to socket2 so no transition is missed.
            if _query_special_visible():
                self.visible_event.set()
            else:
                self.visible_event.clear()
            buf = ""
            while not self.stop_event.is_set():
                try:
                    chunk = sock.recv(4096)
                except TimeoutError:
                    continue
                except OSError:
                    return
                if not chunk:
                    return
                buf += chunk.decode("utf-8", errors="replace")
                while "\n" in buf:
                    line, buf = buf.split("\n", 1)
                    self._handle_hypr_event(line)

    def _handle_hypr_event(self, line: str) -> None:
        if not line.startswith("activespecial>>"):
            return
        ws_name = line[len("activespecial>>") :].split(",", 1)[0]
        if ws_name == SPECIAL_FULL:
            self.visible_event.set()
        elif not _query_special_visible():
            self.visible_event.clear()

    def _hide_special(self) -> None:
        lua = 'function() require("hyprland.quickapps").toggle("sandbox") end'
        with contextlib.suppress(OSError):
            subprocess.Popen(["hyprctl", "dispatch", lua], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def do_activate(self) -> None:
        if self.sandbox_pid <= 1 or not _is_hyprland_alive(self.sandbox_pid):
            self.quit()
            return
        if (display := Gdk.Display.get_default()) is not None:
            css = Gtk.CssProvider()
            css.load_from_string(f"window {{ background: {_load_theme_bg()}; }} label {{ color: #8b949e; font-size: 14px; }}")
            Gtk.StyleContext.add_provider_for_display(display, css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

        win = Gtk.ApplicationWindow(application=self, title=WINDOW_TITLE, decorated=False)
        win.set_default_size(1280, 720)
        pic = Gtk.Picture(content_fit=Gtk.ContentFit.CONTAIN, can_shrink=True, hexpand=True, vexpand=True)
        label = Gtk.Label(label="Connecting to agent sandbox…", halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
        self.picture, self.placeholder = pic, label

        overlay = Gtk.Overlay(child=pic)
        overlay.add_overlay(label)
        keys = Gtk.EventControllerKey()
        keys.connect("key-pressed", self._on_key_pressed)
        win.add_controller(keys)
        win.set_child(overlay)
        win.connect("close-request", self._on_close_request)
        win.present()

        threading.Thread(target=self._visibility_loop, name="sandbox-vis", daemon=True).start()
        threading.Thread(target=self._capture_loop, name="sandbox-cap", daemon=True).start()

    def _on_close_request(self, _win: Gtk.Window) -> bool:
        self.stop_event.set()
        if self.state_path.is_file() and _is_hyprland_alive(self.sandbox_pid):
            hal_bin = Path.home() / ".local/bin/hal"
            with contextlib.suppress(OSError):
                subprocess.Popen(
                    [str(hal_bin) if hal_bin.is_file() else "hal", "sandbox", "stop"],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                )
        return False

    def _on_key_pressed(
        self,
        _ctrl: Gtk.EventControllerKey,
        keyval: int,
        _keycode: int,
        _state: Gdk.ModifierType,
    ) -> bool:
        if keyval == Gdk.KEY_Escape:
            self._hide_special()
            return True
        return False

    def do_shutdown(self) -> None:
        self.stop_event.set()
        self.visible_event.set()
        Gtk.Application.do_shutdown(self)


def main(argv: list[str]) -> int:
    if os.environ.get("HAL_SANDBOX"):
        return 0
    parser = argparse.ArgumentParser(description="Live read-only GTK4 peek viewer for HAL agent sandbox")
    parser.add_argument("--state", type=Path, required=True, help="Path to host hal_sandbox state JSON")
    app = SandboxPeekApp(parser.parse_args(argv).state)
    for sig in (signal.SIGINT, signal.SIGTERM):
        GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, sig, lambda: app.quit() or False)
    return app.run([])


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
