#!/usr/bin/env python3
"""Read-only GTK4 live peek viewer for the running HAL agent sandbox.

Streams frames from the sandbox's headless Wayland display via `grim -t ppm -` only while
`special:sandbox` is visible on the host compositor (0% CPU when hidden), and exits
automatically when the sandbox stops.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import signal
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any

import gi

gi.require_version("Gdk", "4.0")
gi.require_version("Gio", "2.0")
gi.require_version("GLib", "2.0")
gi.require_version("GLibUnix", "2.0")
gi.require_version("Gtk", "4.0")

from gi.repository import Gdk, Gio, GLib, GLibUnix, Gtk  # noqa: E402

APP_ID = "hal.sandbox.peek"
WINDOW_TITLE = "Agent Sandbox"
SPECIAL_FULL = "special:sandbox"
FRAME_INTERVAL_SEC = 0.08
IDLE_POLL_SEC = 0.8


def _read_ppm_tokens(data: bytes, count: int) -> tuple[list[bytes], int]:
    n, pos = len(data), 0
    tokens: list[bytes] = []
    while len(tokens) < count:
        while pos < n and data[pos] in b" \t\r\n":
            pos += 1
        if pos >= n:
            raise ValueError("truncated PPM header")
        if data[pos] == ord("#"):
            nl = data.find(b"\n", pos)
            if nl < 0:
                raise ValueError("unterminated PPM comment")
            pos = nl + 1
            continue
        start = pos
        while pos < n and data[pos] not in b" \t\r\n#":
            pos += 1
        tokens.append(data[start:pos])
    return tokens, pos


def parse_ppm(data: bytes) -> tuple[int, int, bytes]:
    """Parse a binary P6 PPM image buffer into (width, height, rgb_bytes)."""
    tokens, pos = _read_ppm_tokens(data, 4)
    if tokens[0] != b"P6":
        raise ValueError(f"unsupported PPM magic: {tokens[0]!r}")
    width, height, maxval = int(tokens[1]), int(tokens[2]), int(tokens[3])
    if width <= 0 or height <= 0 or maxval != 255:
        raise ValueError(f"invalid PPM dimensions/maxval: {width}x{height} ({maxval})")
    if pos >= len(data) or data[pos] not in b" \t\r\n":
        raise ValueError("missing whitespace after PPM header")
    pixel_start = pos + 1
    expected = width * height * 3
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
    if start < 0 or end <= start:
        return False
    return stat[start + 1 : end] == "Hyprland" and not stat[end + 2 :].lstrip().startswith("Z")


def _load_theme_bg() -> str:
    cfg = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "quickshell/ui.json"
    try:
        data = json.loads(cfg.read_text(encoding="utf-8"))
        colors = data.get("colors") or {}
        color = str(colors.get("bg_deep") or colors.get("bgDeep") or "")
        if color.startswith("#") and len(color) in {4, 7}:
            return color
    except (OSError, ValueError):
        pass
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
    rt = os.environ.get("XDG_RUNTIME_DIR", "")
    sig = os.environ.get("HYPRLAND_INSTANCE_SIGNATURE", "")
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
        self.visible_event.set()
        self.frame_lock = threading.Lock()
        self.pending_frame: tuple[int, int, bytes] | None = None
        self.frame_scheduled = False

    def _read_state(self) -> dict[str, Any]:
        try:
            data = json.loads(self.state_path.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except (OSError, ValueError):
            return {}

    def _build_sandbox_env(self) -> dict[str, str]:
        env = dict(os.environ)
        if self.state.get("runtimeDir"):
            env["XDG_RUNTIME_DIR"] = str(self.state["runtimeDir"])
        if self.state.get("waylandDisplay"):
            env["WAYLAND_DISPLAY"] = str(self.state["waylandDisplay"])
        if self.state.get("hyprlandSignature"):
            env["HYPRLAND_INSTANCE_SIGNATURE"] = str(self.state["hyprlandSignature"])
        return env

    def _apply_pending_frame(self) -> bool:
        with self.frame_lock:
            frame = self.pending_frame
            self.pending_frame = None
            self.frame_scheduled = False
        if frame is None or self.picture is None:
            return False
        width, height, rgb = frame
        texture = Gdk.MemoryTexture.new(width, height, Gdk.MemoryFormat.R8G8B8, GLib.Bytes.new(rgb), width * 3)
        self.picture.set_paintable(texture)
        if self.placeholder is not None and self.placeholder.get_visible():
            self.placeholder.set_visible(False)
        return False

    def _capture_loop(self) -> None:
        while not self.stop_event.is_set():
            if not self.state_path.is_file() or not _is_hyprland_alive(self.sandbox_pid):
                GLib.idle_add(self.quit)
                return
            if not self.visible_event.wait(timeout=IDLE_POLL_SEC):
                continue
            t0 = time.monotonic()
            self._capture_once()
            remaining = FRAME_INTERVAL_SEC - (time.monotonic() - t0)
            if remaining > 0:
                self.stop_event.wait(timeout=remaining)

    def _capture_once(self) -> None:
        try:
            proc = subprocess.run(
                ["grim", "-t", "ppm", "-"],
                env=self.sandbox_env,
                capture_output=True,
                timeout=2.0,
                check=False,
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
        sock_path = _host_socket2_path()
        if sock_path is None:
            return
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            try:
                sock.settimeout(1.0)
                sock.connect(str(sock_path))
            except OSError:
                return
            # Query initial visibility after subscribing to socket2 so no transition is missed.
            if not _query_special_visible():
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
        payload = line[len("activespecial>>") :]
        ws_name = payload.split(",", 1)[0]
        if ws_name == SPECIAL_FULL:
            self.visible_event.set()
        elif not _query_special_visible():
            self.visible_event.clear()

    def _hide_special(self) -> None:
        lua = 'function() require("hyprland.specials").toggle("sandbox") end'
        with contextlib.suppress(OSError):
            subprocess.Popen(["hyprctl", "dispatch", lua], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def do_activate(self) -> None:
        if self.sandbox_pid <= 1 or not _is_hyprland_alive(self.sandbox_pid):
            self.quit()
            return
        bg = _load_theme_bg()
        css = Gtk.CssProvider()
        css.load_from_string(f"window {{ background: {bg}; }} label {{ color: #8b949e; font-size: 14px; }}")
        display = Gdk.Display.get_default()
        if display is not None:
            Gtk.StyleContext.add_provider_for_display(display, css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

        win = Gtk.ApplicationWindow(application=self)
        win.set_title(WINDOW_TITLE)
        win.set_decorated(False)
        win.set_default_size(1280, 720)

        overlay = Gtk.Overlay()
        pic = Gtk.Picture()
        pic.set_content_fit(Gtk.ContentFit.CONTAIN)
        pic.set_can_shrink(True)
        pic.set_hexpand(True)
        pic.set_vexpand(True)
        self.picture = pic
        overlay.set_child(pic)

        label = Gtk.Label(label="Connecting to agent sandbox…")
        label.set_halign(Gtk.Align.CENTER)
        label.set_valign(Gtk.Align.CENTER)
        self.placeholder = label
        overlay.add_overlay(label)

        keys = Gtk.EventControllerKey()
        keys.connect("key-pressed", self._on_key_pressed)
        win.add_controller(keys)

        win.set_child(overlay)
        win.connect("close-request", lambda _w: self.stop_event.set() or False)
        win.present()

        threading.Thread(target=self._visibility_loop, name="sandbox-vis", daemon=True).start()
        threading.Thread(target=self._capture_loop, name="sandbox-cap", daemon=True).start()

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
    parser = argparse.ArgumentParser(description="Live read-only GTK4 peek viewer for HAL agent sandbox")
    parser.add_argument("--state", type=Path, required=True, help="Path to host hal_sandbox state JSON")
    args = parser.parse_args(argv)
    app = SandboxPeekApp(args.state)
    for sig in (signal.SIGINT, signal.SIGTERM):
        GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, sig, lambda: app.quit() or False)
    return app.run([])


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
