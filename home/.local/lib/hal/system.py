"""Network, screenshot/OCR, clipboard, cloud drives, sleep inhibition, and power."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from hal import DESTRUCTIVE_POWER, HalError, hypr, ipc


def _stdout_lines(proc: Any) -> list[str]:
    return [line.strip() for line in proc.stdout.decode(errors="replace").splitlines() if line.strip()]


def _run_wifi_tool(act: str, target: str, extra: tuple[str, ...]) -> dict[str, Any]:
    argv = [ipc.libexec("wifi"), act, *([target] if target else []), *extra]
    if act == "join":
        res = subprocess.run(argv, capture_output=True, check=False)
        if res.returncode != 0:
            raise HalError((res.stderr or res.stdout).decode(errors="replace").strip() or f"wifi join failed (exit {res.returncode})", code=res.returncode)
        out = res.stdout.decode(errors="replace").strip()
    else:
        out = ipc.run(argv, timeout=15.0, check=True).stdout.decode(errors="replace").strip()
    return {"action": act, **({"output": out} if out else {"ok": True})}


def op_network(domain: str = "status", action: str = "status", target: str = "", extra: tuple[str, ...] = ()) -> Any:
    dom = (domain or "status").lower()
    act = (action or "status").lower()
    if dom == "status":
        return ipc.qs_hal("net", "status", "status", "")
    if dom == "wifi":
        if act in {"join", "share"}:
            return _run_wifi_tool(act, target, extra)
        return ipc.qs_hal("net", "wifi", act, target)
    if dom == "bluetooth":
        return ipc.qs_hal("net", "bluetooth", act, target)
    if dom in {"dns", "tailscale", "vpn"}:
        if act == "status":
            return ipc.run_json([ipc.libexec("network"), "status"])
        if dom == "vpn":
            argv = [ipc.libexec("network"), "vpn", *([action, target] if target else ["toggle", action])]
        else:
            argv = [ipc.libexec("network"), dom, action]
        txt = ipc.run(argv, check=True).stdout.decode(errors="replace").strip()
        try:
            return json.loads(txt)
        except json.JSONDecodeError:
            return {"output": txt or "ok"}
    raise HalError(f"unknown network domain: {domain} (expected status|wifi|bluetooth|dns|tailscale|vpn)", code=2)


def _grim_args(base: list[str], geom: str | None, monitor: str | None, dest: str) -> list[str]:
    extra = ["-g", geom] if geom else (["-o", monitor] if monitor else [])
    return [*base, *extra, dest]


def _resolve_capture_path(output: str | None) -> Path:
    if output:
        out_path = Path(output).expanduser()
        out_path.parent.mkdir(parents=True, exist_ok=True)
        return out_path
    shots = Path.home() / "Pictures/Screenshots"
    shots.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(UTC).astimezone().strftime("%Y-%m-%d_%H-%M-%S")
    out_path = shots / f"hal_{stamp}.png"
    if out_path.exists():
        fd, tmp = tempfile.mkstemp(prefix=f"hal_{stamp}_", suffix=".png", dir=shots)
        os.close(fd)
        return Path(tmp)
    return out_path


def _resolve_capture_geom(label: str, mode: str, window: str | None, geom: str | None) -> tuple[str | None, dict[str, Any] | None]:
    if mode == "window" or window is not None:
        return hypr.window_geometry(window or "")
    if mode == "region" and not geom:
        raise HalError(f"region {label} requires --geom 'X,Y WxH'", code=2)
    return geom, None


def op_screenshot(
    kind: str = "screen",
    *,
    geom: str | None = None,
    monitor: str | None = None,
    window: str | None = None,
    output: str | None = None,
    to_clipboard: bool = False,
    interactive_allowed: bool = True,
) -> dict[str, Any]:
    mode = (kind or "screen").lower()
    if mode not in {"screen", "region", "window", "fullscreen"}:
        raise HalError(f"unknown screenshot mode: {kind} (expected screen|window|region|fullscreen)", code=2)
    if mode in {"region", "fullscreen"} and interactive_allowed and not any((geom, monitor, window is not None, output, to_clipboard)):
        script = ipc.libexec("screenshot")
        os.execv(script, [script, mode])
        return {"interactive": mode}

    geom, win_meta = _resolve_capture_geom("screenshot", mode, window, geom)
    out_path = _resolve_capture_path(output)
    ipc.run(_grim_args([ipc.find_bin("grim"), "-l", "1"], geom, monitor, str(out_path)), check=True)
    if not out_path.is_file():
        raise HalError(f"screenshot output not written: {out_path}")
    if to_clipboard:
        ipc.run([ipc.find_bin("wl-copy"), "--type", "image/png"], input_bytes=out_path.read_bytes())
    res: dict[str, Any] = {"path": str(out_path), "bytes": out_path.stat().st_size}
    if win_meta:
        res.update(window=win_meta.get("class"), geom=geom)
    return res


def op_ocr(
    kind: str = "",
    *,
    geom: str | None = None,
    monitor: str | None = None,
    window: str | None = None,
    lang: str | None = None,
    to_clipboard: bool = False,
    interactive_allowed: bool = True,
) -> dict[str, Any]:
    mode = (kind or "").lower()
    if mode not in {"", "screen", "window", "region"}:
        raise HalError(f"unknown ocr mode: {kind} (expected screen|window|region)", code=2)
    if mode in {"", "region"} and interactive_allowed and not any((geom, monitor, window is not None, lang, to_clipboard)):
        script = ipc.libexec("ocr")
        os.execv(script, [script])
        return {"interactive": True}

    geom, win_meta = _resolve_capture_geom("ocr", mode, window, geom)
    img = ipc.run(_grim_args([ipc.find_bin("grim")], geom, monitor, "-"), check=True).stdout
    ocr_lang = lang or os.environ.get("OCR_LANG") or "eng"
    tess = ipc.run(
        [ipc.find_bin("tesseract"), "stdin", "stdout", "-l", ocr_lang, "-c", "preserve_interword_spaces=1"],
        input_bytes=img,
        timeout=15.0,
        check=True,
    )
    text = tess.stdout.decode(errors="replace").strip()
    if to_clipboard and text:
        ipc.run([ipc.find_bin("wl-copy")], input_bytes=text.encode())
    return {"text": text, "lang": ocr_lang, "chars": len(text), **({"window": win_meta.get("class")} if win_meta else {})}


def op_clipboard(action: str = "list", arg: str = "") -> Any:
    act = action.lower()
    if act == "list":
        limit = int(arg) if arg.isdigit() else 20
        proc = ipc.run([ipc.find_bin("cliphist"), "-preview-width", "500", "list"], check=True)
        items = [
            {"id": cid, "preview": preview}
            for line in proc.stdout.decode(errors="replace").splitlines()[:limit]
            if "\t" in line
            for cid, preview in [line.split("\t", 1)]
        ]
        return {"count": len(items), "items": items}
    if act == "get":
        if not arg:
            return {"text": ipc.run([ipc.find_bin("wl-paste"), "--no-newline"]).stdout.decode(errors="replace")}
        return {"id": arg, "text": ipc.run([ipc.find_bin("cliphist"), "decode", arg], check=True).stdout.decode(errors="replace")}
    if act == "copy":
        ipc.run([ipc.find_bin("wl-copy")], input_bytes=arg.encode(), check=True)
        return {"copied": len(arg)}
    if act == "wipe":
        ipc.run([ipc.find_bin("cliphist"), "wipe"], check=True)
        return {"wiped": True}
    raise HalError(f"unknown clipboard action: {action}", code=2)


def op_cloud(action: str = "list", name: str = "", extra: str = "") -> Any:
    act = action.lower()
    if act == "list":
        lines = _stdout_lines(ipc.run([ipc.libexec("cloud-drive")], check=True))
        return {"mounts": lines, "output": "\n".join(lines)}
    if act in ("add", "client"):
        argv = [ipc.libexec("cloud-drive"), act, *(a for a in (name, extra) if a)]
        if sys.stdin.isatty() and sys.stdout.isatty():
            res = subprocess.run(argv, check=False)
            if res.returncode != 0:
                raise HalError(f"cloud {act} failed (exit {res.returncode})", code=res.returncode)
            return {"action": act, "ok": True}
        out = ipc.run(argv, timeout=30.0, check=True).stdout.decode(errors="replace").strip()
        return {"action": act, "output": out}
    if act == "remove":
        if not name:
            raise HalError("cloud remove requires mount name", code=2)
        out = ipc.run([ipc.libexec("cloud-drive"), "remove", name], check=True).stdout.decode(errors="replace").strip()
        return {"action": "remove", "name": name, "output": out}
    raise HalError(f"unknown cloud action: {action} (expected list|add|client|remove)", code=2)


def parse_sleep_blockers(raw_json: str) -> list[dict[str, Any]]:
    try:
        parsed = json.loads(raw_json)
    except json.JSONDecodeError:
        return []
    data = parsed.get("data") if isinstance(parsed, dict) else None
    rows = data[0] if isinstance(data, list) and data and isinstance(data[0], list) else []
    blockers: list[dict[str, Any]] = []
    for row in rows:
        if not isinstance(row, list) or len(row) < 4:
            continue
        what, who, why, mode = str(row[0] or ""), str(row[1] or "").strip() or "Unknown", str(row[2] or "").strip(), str(row[3] or "")
        if mode != "block" or "sleep" not in what.split(":"):
            continue
        blockers.append(
            {
                "what": what,
                "who": who,
                "why": why,
                "uid": int(row[4]) if len(row) > 4 and isinstance(row[4], int) else 0,
                "pid": int(row[5]) if len(row) > 5 and isinstance(row[5], int) else 0,
                "label": f"{who}: {why}" if why else who,
            }
        )
    return blockers


def sleep_blockers() -> list[dict[str, Any]]:
    proc = ipc.run(
        [
            "busctl",
            "call",
            "org.freedesktop.login1",
            "/org/freedesktop/login1",
            "org.freedesktop.login1.Manager",
            "ListInhibitors",
            "--json=short",
        ],
        timeout=3.0,
    )
    return parse_sleep_blockers(proc.stdout.decode(errors="replace")) if proc.returncode == 0 else []


def build_inhibit_argv(cmd: list[str], *, who: str | None = None, why: str | None = None) -> list[str]:
    if not cmd:
        raise HalError("run requires a command (e.g. 'hal run --who Agent -- cmd ...')", code=2)
    who_val = (who or "").strip() or Path(cmd[0]).name or cmd[0]
    why_val = (why or "").strip() or f"Running {who_val}"
    return [ipc.find_bin("systemd-inhibit"), "--what=sleep", "--mode=block", f"--who={who_val}", f"--why={why_val}", "--", *cmd]


def op_run(cmd: list[str], *, who: str | None = None, why: str | None = None) -> None:
    argv = build_inhibit_argv(cmd, who=who, why=why)
    os.execvp(argv[0], argv)


def _exec_destructive_power(act: str, *, confirm: bool, when_done: bool, lock: bool) -> dict[str, Any]:
    if not confirm:
        raise HalError(
            "I'm sorry, I'm afraid I can't do that. Pass --confirm to proceed.",
            code=2,
            tip=f"run 'hal power {act} --confirm' if you really want to {act}",
        )
    if when_done:
        if act not in {"suspend", "reboot", "poweroff"}:
            raise HalError(f"--when-done is only supported for suspend, reboot, or poweroff (not {act})", code=2)
        return ipc.qs_hal("power", "queue", act, "" if lock else "no-lock")
    argv = [ipc.find_bin("hyprctl"), "dispatch", "hl.dsp.exit()"] if act == "logout" else ["systemctl", act]
    ipc.run(argv, check=True)
    return {"power": act, "executed": True}


def op_power(action: str, *, confirm: bool = False, when_done: bool = False, lock: bool = True) -> dict[str, Any]:
    act = action.lower()
    if act == "status":
        status = ipc.qs_hal("power", "status", "", "")
        blockers = sleep_blockers()
        return {"pending": status.get("pending") or "", "label": status.get("label") or "", "blocked": bool(blockers), "blockers": blockers}
    if act == "cancel":
        return ipc.qs_hal("power", "cancel", "", "")
    if act == "lock":
        return ipc.qs_hal("panel", act, "", "")
    if act in DESTRUCTIVE_POWER:
        return _exec_destructive_power(act, confirm=confirm, when_done=when_done, lock=lock)
    raise HalError(
        f"unknown power action: {action} (expected status|cancel|lock|suspend|logout|reboot|poweroff)",
        code=2,
    )
