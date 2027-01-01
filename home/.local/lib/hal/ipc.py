"""Low-level bridges to Quickshell IPC, Hyprland, libexec helpers, and geometry checks."""

from __future__ import annotations

import json
import os
import shutil
import socket
import subprocess
import time
from collections.abc import Callable
from pathlib import Path
from typing import Any

from hal import HalError


def runtime_dir() -> Path:
    return Path(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}")


def state_dir() -> Path:
    return Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")


def _libexec_dir() -> Path:
    # Works both from a repo checkout and stowed $HOME prefix.
    sibling = Path(__file__).resolve().parents[2] / "libexec/hal"
    return sibling if sibling.is_dir() else Path.home() / ".local/libexec/hal"


def _first_executable(paths: tuple[Path, ...]) -> str | None:
    for path in paths:
        if path.is_file() and os.access(path, os.X_OK):
            return str(path)
    return None


def libexec(name: str) -> str:
    found = _first_executable((_libexec_dir() / name, Path.home() / ".local/libexec/hal" / name)) or shutil.which(name)
    if found:
        return found
    raise HalError(f"required helper not found: {name}")


def find_bin(name: str) -> str:
    found = shutil.which(name) or _first_executable((_libexec_dir() / name,))
    if found:
        return found
    raise HalError(f"required program not found: {name}")


def read_proc_stat(pid: int, *, proc_root: Path = Path("/proc")) -> tuple[str, str, int] | None:
    """Read (comm, state, ppid) from /proc/<pid>/stat, or None if unavailable."""
    try:
        text = (proc_root / str(pid) / "stat").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    lparen, rparen = text.find("("), text.rfind(")")
    if lparen < 0 or rparen <= lparen:
        return None
    rest = text[rparen + 2 :].split()
    if len(rest) < 2:
        return None
    try:
        return text[lparen + 1 : rparen], rest[0], int(rest[1])
    except ValueError:
        return None


def run(
    argv: list[str],
    *,
    input_bytes: bytes | None = None,
    timeout: float = 10.0,
    check: bool = False,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[bytes]:
    try:
        proc = subprocess.run(argv, input=input_bytes, capture_output=True, timeout=timeout, env=env, check=False)
    except FileNotFoundError as exc:
        raise HalError(f"program not found: {argv[0]}") from exc
    except subprocess.TimeoutExpired as exc:
        raise HalError(f"command timed out: {' '.join(argv)}") from exc
    if check and proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).decode(errors="replace").strip()
        raise HalError(detail or f"command failed ({proc.returncode}): {' '.join(argv)}")
    return proc


def run_json(argv: list[str], *, timeout: float = 10.0, env: dict[str, str] | None = None) -> Any:
    proc = run(argv, timeout=timeout, check=True, env=env)
    text = proc.stdout.decode(errors="replace").strip()
    return json.loads(text) if text else None


def qs_hal(fn: str, *args: str, timeout: float = 6.0) -> Any:
    proc = run([find_bin("qs"), "ipc", "call", "hal", fn, *args], timeout=timeout)
    out = proc.stdout.decode(errors="replace").strip()
    if proc.returncode != 0 or not out:
        err = proc.stderr.decode(errors="replace").strip()
        raise HalError(err or f"quickshell IPC unavailable (hal.{fn})")
    try:
        payload = json.loads(out)
    except json.JSONDecodeError as exc:
        raise HalError(f"malformed IPC response from hal.{fn}: {out[:160]}") from exc
    if not payload.get("ok"):
        raise HalError(str(payload.get("error") or f"hal.{fn} failed"))
    return payload.get("data")


def wait_until(timeout: float, interval: float, pred: Callable[[], Any]) -> Any:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := pred():
            return result
        time.sleep(interval)
    return None


def latest_hypr_signature(run_dir: Path | None = None) -> str | None:
    hypr_dir = (run_dir if run_dir is not None else runtime_dir()) / "hypr"
    if not hypr_dir.is_dir():
        return None
    candidates = sorted(
        (d for d in hypr_dir.iterdir() if (d / ".socket.sock").is_socket()),
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    return candidates[0].name if candidates else None


def hypr_socket_path() -> Path | None:
    sig = os.environ.get("HYPRLAND_INSTANCE_SIGNATURE")
    if not sig:
        return None
    sock_path = runtime_dir() / "hypr" / sig / ".socket.sock"
    return sock_path if sock_path.exists() else None


def hypr_socket_query(command: str, *, timeout: float = 1.0) -> str | None:
    """Query Hyprland's IPC socket directly (~0.2 ms) instead of spawning hyprctl."""
    sock_path = hypr_socket_path()
    if sock_path is None:
        return None
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            sock.connect(str(sock_path))
            sock.sendall(command.encode("utf-8"))
            chunks: list[bytes] = []
            while chunk := sock.recv(4096):
                chunks.append(chunk)
        return b"".join(chunks).decode("utf-8", errors="replace")
    except OSError:
        return None


def hypr_json(cmd: str, *, timeout: float = 5.0, env: dict[str, str] | None = None) -> Any:
    return run_json([find_bin("hyprctl"), cmd, "-j"], timeout=timeout, env=env)


def hypr_dispatch(lua_expr: str, *, env: dict[str, str] | None = None) -> str:
    proc = run([find_bin("hyprctl"), "dispatch", lua_expr], timeout=5.0, env=env)
    out = proc.stdout.decode(errors="replace").strip()
    if proc.returncode != 0 or (out and out != "ok"):
        raise HalError(out or proc.stderr.decode(errors="replace").strip() or "hyprctl dispatch failed")
    return out or "ok"


def hypr_eval(lua_expr: str, *, env: dict[str, str] | None = None) -> str:
    proc = run([find_bin("hyprctl"), "eval", lua_expr], timeout=5.0, env=env)
    out = proc.stdout.decode(errors="replace").strip()
    if proc.returncode != 0:
        raise HalError(out or proc.stderr.decode(errors="replace").strip() or "hyprctl eval failed")
    return out


def lua_quote(text: str) -> str:
    escaped = text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
    return f'"{escaped}"'


def _active_monitor_rects(monitors: list[dict[str, Any]]) -> list[dict[str, Any]]:
    active = []
    for m in monitors:
        if m.get("name") == "FALLBACK" or m.get("disabled") or m.get("x", 0) <= -10000:
            continue
        scale = float(m.get("scale") or 1) or 1.0
        turned = int(m.get("transform") or 0) % 2 == 1
        w = round((m["height"] if turned else m["width"]) / scale)
        h = round((m["width"] if turned else m["height"]) / scale)
        active.append({"name": m["name"], "x": int(m["x"]), "y": int(m["y"]), "w": w, "h": h})
    return active


def _rects_overlap(a: dict[str, Any], b: dict[str, Any]) -> bool:
    return a["x"] < b["x"] + b["w"] and b["x"] < a["x"] + a["w"] and a["y"] < b["y"] + b["h"] and b["y"] < a["y"] + a["h"]


def _rects_touch(a: dict[str, Any], b: dict[str, Any]) -> bool:
    side = (a["x"] + a["w"] == b["x"] or b["x"] + b["w"] == a["x"]) and a["y"] < b["y"] + b["h"] and b["y"] < a["y"] + a["h"]
    stacked = (a["y"] + a["h"] == b["y"] or b["y"] + b["h"] == a["y"]) and a["x"] < b["x"] + b["w"] and b["x"] < a["x"] + a["w"]
    return side or stacked


def monitors_valid(monitors: list[dict[str, Any]]) -> dict[str, Any]:
    active = _active_monitor_rects(monitors)
    overlaps = [
        (active[i]["name"], active[j]["name"])
        for i in range(len(active))
        for j in range(i + 1, len(active))
        if _rects_overlap(active[i], active[j])
    ]
    connected = True
    if len(active) > 1:
        seen, queue = {0}, [0]
        while queue:
            cur = queue.pop(0)
            for j in range(len(active)):
                if j not in seen and _rects_touch(active[cur], active[j]):
                    seen.add(j)
                    queue.append(j)
        connected = len(seen) == len(active)
    return {"valid": not overlaps and connected, "overlaps": overlaps, "connected": connected}
