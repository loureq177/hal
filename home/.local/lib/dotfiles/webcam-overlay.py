#!/usr/bin/env python3
"""Borderless, freely resizable webcam overlay with live center-crop (GTK4 + GStreamer)
and V4L2 camera discovery (`--list`, `--resolve [DEVICE]`)."""

from __future__ import annotations

import fcntl
import importlib
import json
import os
import signal
import struct
import sys
from pathlib import Path

VIDIOC_QUERYCAP = 0x80685600
V4L2_CAP_VIDEO_CAPTURE = 0x00000001
V4L2_CAP_VIDEO_CAPTURE_MPLANE = 0x00001000
V4L2_CAP_DEVICE_CAPS = 0x80000000
V4L2_CAPTURE_MASK = V4L2_CAP_VIDEO_CAPTURE | V4L2_CAP_VIDEO_CAPTURE_MPLANE


def _clean_camera_name(raw: str, fallback: str) -> str:
    name = raw.strip()
    if ": " in name:
        head, tail = name.split(": ", 1)
        if head and (head.startswith(tail) or tail.startswith(head)):
            name = head
    return name or fallback


def _video_sort_key(path: Path) -> tuple[int, str]:
    suffix = path.name.removeprefix("video")
    return (int(suffix), path.name) if suffix.isdigit() else (10**9, path.name)


def query_camera(dev_path: Path) -> dict[str, object] | None:
    """Inspect a /dev/video* node via VIDIOC_QUERYCAP; skip non-capture metadata nodes."""
    try:
        fd = os.open(str(dev_path), os.O_RDONLY | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        buf = bytearray(104)
        fcntl.ioctl(fd, VIDIOC_QUERYCAP, buf)
    except OSError:
        return None
    finally:
        os.close(fd)

    driver_b, card_b, _bus_b, _ver, caps, dev_caps = struct.unpack("16s32s32sIII", buf[:92])
    eff_caps = dev_caps if (caps & V4L2_CAP_DEVICE_CAPS) else caps
    driver = driver_b.split(b"\0", 1)[0].decode("utf-8", "replace").strip()
    card = card_b.split(b"\0", 1)[0].decode("utf-8", "replace").strip()
    is_capture = bool(eff_caps & V4L2_CAPTURE_MASK)
    is_virtual = driver == "v4l2 loopback"
    if not is_capture and not is_virtual:
        return None
    return {
        "device": str(dev_path),
        "name": _clean_camera_name(card, dev_path.name),
        "ready": is_capture,
        "virtual": is_virtual,
    }


def list_cameras(dev_root: Path = Path("/dev")) -> list[dict[str, object]]:
    """Return usable V4L2 capture cameras and v4l2loopback virtual/phone cameras."""
    found: list[dict[str, object]] = []
    for path in sorted(dev_root.glob("video*"), key=_video_sort_key):
        if info := query_camera(path):
            found.append(info)
    counts: dict[str, int] = {}
    for cam in found:
        name = str(cam["name"])
        counts[name] = counts.get(name, 0) + 1
    for cam in found:
        name = str(cam["name"])
        if counts[name] > 1:
            cam["name"] = f"{name} ({Path(str(cam['device'])).name})"
    return found


def resolve_camera(pref: str = "auto", cameras: list[dict[str, object]] | None = None) -> tuple[str | None, str]:
    """Resolve 'auto' or an explicit /dev/videoN path into (device_path, error_message)."""
    cams = list_cameras() if cameras is None else cameras
    want = (pref or "auto").strip()
    if not want or want == "auto":
        for cam in cams:
            if cam.get("ready"):
                return str(cam["device"]), ""
        if cams:
            first = cams[0]
            return None, f"{first['name']} ({first['device']}) is not streaming yet"
        return None, "No camera found"

    by_dev = {str(c["device"]): c for c in cams}
    cam = by_dev.get(want)
    if cam is None:
        return None, f"Camera {want} is not available"
    if not cam.get("ready"):
        return None, f"{cam['name']} ({want}) is not streaming yet"
    return want, ""


def _cli_query(args: list[str]) -> int:
    if args[0] == "--list":
        print(json.dumps(list_cameras()))
        return 0
    pref = args[1] if len(args) > 1 else "auto"
    dev, err = resolve_camera(pref)
    if dev is None:
        print(err, file=sys.stderr)
        return 1
    print(dev)
    return 0


if __name__ == "__main__" and len(sys.argv) >= 2 and sys.argv[1] in ("--list", "--resolve"):
    raise SystemExit(_cli_query(sys.argv[1:]))

gi = importlib.import_module("gi")

_gi_mods = (("Gdk", "4.0"), ("Gio", "2.0"), ("GLib", "2.0"), ("GLibUnix", "2.0"), ("Gst", "1.0"), ("Gtk", "4.0"))
for _mod, _ver in _gi_mods:
    gi.require_version(_mod, _ver)

Gdk, Gio, GLib, GLibUnix, Gst, Gtk = (importlib.import_module(f"gi.repository.{m}") for m, _ in _gi_mods)

MIN_SIDE = 120
EDGE_GRAB = 14
_PIPELINE_TAIL = "! videoconvert ! queue leaky=downstream max-size-buffers=1 ! gtk4paintablesink name=sink sync=false"

_EDGE_CURSORS = {
    (True, False, True, False): (Gdk.SurfaceEdge.NORTH_WEST, "nwse-resize"),
    (False, True, True, False): (Gdk.SurfaceEdge.NORTH_EAST, "nesw-resize"),
    (True, False, False, True): (Gdk.SurfaceEdge.SOUTH_WEST, "nesw-resize"),
    (False, True, False, True): (Gdk.SurfaceEdge.SOUTH_EAST, "nwse-resize"),
    (True, False, False, False): (Gdk.SurfaceEdge.WEST, "ew-resize"),
    (False, True, False, False): (Gdk.SurfaceEdge.EAST, "ew-resize"),
    (False, False, True, False): (Gdk.SurfaceEdge.NORTH, "ns-resize"),
    (False, False, False, True): (Gdk.SurfaceEdge.SOUTH, "ns-resize"),
}


def edge_at(x: float, y: float, w: int, h: int) -> tuple[Gdk.SurfaceEdge | None, str]:
    """Return the resize edge and cursor name for a pointer point inside the window."""
    if w <= 0 or h <= 0:
        return None, "grab"
    return _EDGE_CURSORS.get((x <= EDGE_GRAB, x >= w - EDGE_GRAB, y <= EDGE_GRAB, y >= h - EDGE_GRAB), (None, "grab"))


def build_pipeline(device: str, mjpeg: bool) -> tuple[Gst.Pipeline, Gst.Element]:
    """Build a low-latency v4l2 -> gtk4paintablesink pipeline."""
    mjpeg_chain = "! image/jpeg,width=[640,1280],height=[360,720],framerate=[15/1,30/1] ! jpegdec " if mjpeg else ""
    pipeline = Gst.parse_launch(f"v4l2src name=src {mjpeg_chain}{_PIPELINE_TAIL}")
    assert isinstance(pipeline, Gst.Pipeline)
    src, sink = pipeline.get_by_name("src"), pipeline.get_by_name("sink")
    assert src is not None and sink is not None
    src.set_property("device", device)
    return pipeline, sink


class WebcamApp(Gtk.Application):
    def __init__(self, device: str, width: int, height: int, title: str, prefer_raw: bool = False) -> None:
        super().__init__(application_id=None, flags=Gio.ApplicationFlags.NON_UNIQUE)
        self.device = device
        self.init_w = max(MIN_SIDE, width)
        self.init_h = max(MIN_SIDE, height)
        self.title = title
        self.pipeline: Gst.Pipeline | None = None
        self.picture: Gtk.Picture | None = None
        self.tried_raw = prefer_raw

    def _start_pipeline(self, mjpeg: bool) -> None:
        self._stop_pipeline()
        pipeline, sink = build_pipeline(self.device, mjpeg=mjpeg)
        self.pipeline = pipeline
        if self.picture is not None:
            self.picture.set_paintable(sink.get_property("paintable"))
        if (bus := pipeline.get_bus()) is not None:
            bus.add_signal_watch()
            bus.connect("message::error", self._on_bus_error)
        pipeline.set_state(Gst.State.PLAYING)

    def _stop_pipeline(self) -> None:
        if self.pipeline is not None:
            if (bus := self.pipeline.get_bus()) is not None:
                bus.remove_signal_watch()
            self.pipeline.set_state(Gst.State.NULL)
            self.pipeline = None

    def _on_bus_error(self, _bus: Gst.Bus, _msg: Gst.Message) -> None:
        if not self.tried_raw:
            self.tried_raw = True
            self._start_pipeline(mjpeg=False)
        else:
            self.quit()

    def do_activate(self) -> None:
        if (display := Gdk.Display.get_default()) is not None:
            css = Gtk.CssProvider()
            css.load_from_string("window { background: #000000; }")
            Gtk.StyleContext.add_provider_for_display(display, css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

        win = Gtk.ApplicationWindow(application=self, title=self.title, decorated=False, resizable=True)
        win.set_default_size(self.init_w, self.init_h)
        win.set_size_request(MIN_SIDE, MIN_SIDE)
        pic = Gtk.Picture(content_fit=Gtk.ContentFit.COVER, can_shrink=True, hexpand=True, vexpand=True)
        self.picture = pic

        motion = Gtk.EventControllerMotion()
        motion.connect("motion", lambda _c, x, y: win.set_cursor_from_name(edge_at(x, y, win.get_width(), win.get_height())[1]))
        win.add_controller(motion)

        click = Gtk.GestureClick(button=Gdk.BUTTON_PRIMARY)
        click.connect("pressed", self._on_press, win)
        win.add_controller(click)

        win.set_child(pic)
        win.connect("close-request", lambda _w: self._stop_pipeline() or False)
        self._start_pipeline(mjpeg=not self.tried_raw)
        win.present()

    @staticmethod
    def _on_press(gesture: Gtk.GestureClick, _n_press: int, x: float, y: float, win: Gtk.ApplicationWindow) -> None:
        surface, event = win.get_surface(), gesture.get_current_event()
        if not isinstance(surface, Gdk.Toplevel) or event is None or (device := event.get_device()) is None:
            return
        edge, _cursor = edge_at(x, y, win.get_width(), win.get_height())
        if edge is not None:
            surface.begin_resize(edge, device, Gdk.BUTTON_PRIMARY, x, y, event.get_time())
        else:
            surface.begin_move(device, Gdk.BUTTON_PRIMARY, x, y, event.get_time())

    def do_shutdown(self) -> None:
        self._stop_pipeline()
        Gtk.Application.do_shutdown(self)


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[1] in ("--list", "--resolve"):
        return _cli_query(argv[1:])
    if len(argv) < 4:
        print(f"usage: {argv[0]} [--list | --resolve [DEVICE] | DEVICE WIDTH HEIGHT [TITLE]]", file=sys.stderr)
        return 2
    dev, err = resolve_camera(argv[1]) if argv[1] in ("", "auto") else (argv[1], "")
    if dev is None:
        print(err, file=sys.stderr)
        return 1
    info = query_camera(Path(dev))
    prefer_raw = bool(info and info.get("virtual"))
    Gst.init(None)
    app = WebcamApp(dev, int(argv[2]), int(argv[3]), argv[4] if len(argv) > 4 else "WebcamOverlay", prefer_raw=prefer_raw)
    for sig in (signal.SIGINT, signal.SIGTERM):
        GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, sig, lambda: app.quit() or False)
    return app.run([])


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
