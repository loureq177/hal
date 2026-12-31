"""Quickshell panels, modes, audio, media, brightness, notifications, look, and apps."""

from __future__ import annotations

import math
import re
import subprocess
import threading
from typing import Any

from hal import HalError, health, ipc

_LOCKED_MEDIA_BLOCKED = frozenset({"play", "toggle", "play-pause", "next", "prev", "previous", "seek"})
_DURATION_UNITS = {"h": 3600, "hr": 3600, "hrs": 3600, "m": 60, "min": 60, "mins": 60, "s": 1, "sec": 1, "secs": 1}
_DURATION_PART_RE = re.compile(r"(\d+)\s*([a-z]*)")


def op_panel(action: str = "status", name: str = "", mode: str = "") -> Any:
    return ipc.qs_hal("panel", action, name, mode)


def _resolve_toggle(act: str, current: bool, label: str) -> bool:
    if act in {"on", "off"}:
        return act == "on"
    if act == "toggle":
        return not current
    raise HalError(f"unknown {label} action: {act}")


def _awake_active() -> bool:
    return ipc.run(["systemctl", "--user", "is-active", "--quiet", "awake-inhibit.service"]).returncode == 0


def _mode_awake(act: str) -> dict[str, Any]:
    is_on = _awake_active()
    if act == "status":
        return {"awake": is_on}
    if _resolve_toggle(act, is_on, "awake") != is_on:
        ipc.run([ipc.libexec("awake-toggle")], check=True)
    return {"awake": _awake_active()}


def _mode_battery_care(act: str) -> dict[str, Any]:
    cur = ipc.qs_hal("mode", "status", "", "")
    is_on = bool(cur.get("batteryCare"))
    if act == "status":
        return {"batteryCare": is_on, "supported": bool(cur.get("batteryCareSupported"))}
    want = _resolve_toggle(act, is_on, "battery-care")
    if want != is_on:
        ipc.run([ipc.libexec("battery-care"), "on" if want else "off"], check=True)
    return {"batteryCare": want}


def _mode_timer(act: str, raw_action: str, value: str) -> dict[str, Any]:
    state_file = ipc.runtime_dir() / "timer"
    if act == "status":
        cur = ipc.qs_hal("mode", "status", "", "")
        return {
            "active": bool(cur.get("timerActive")),
            "secondsLeft": int(cur.get("timerLeft") or 0),
            "raw": state_file.read_text().strip() if state_file.is_file() else "",
        }
    if act == "stop":
        ipc.run([ipc.libexec("timer"), "stop"], check=True)
        return {"active": False}
    spec = value if act == "set" else raw_action
    if not spec:
        raise HalError("timer duration required (e.g. 25m, 90s, 1h30m)")
    ipc.run([ipc.libexec("timer"), spec], check=True)
    return {"active": True, "spec": spec}


def _mode_dictation(act: str) -> dict[str, Any]:
    state_file = ipc.runtime_dir() / "dictation"
    if act == "status":
        return {"state": state_file.read_text().strip() if state_file.is_file() else "idle"}
    if act not in {"toggle", "stop", "cancel"}:
        raise HalError(f"unknown dictation action: {act}")
    proc = subprocess.Popen(
        [ipc.libexec("dictation"), *([] if act == "toggle" else [act])],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    threading.Thread(target=proc.wait, daemon=True).start()
    return {"action": act}


def _parse_focus_minutes(raw: str) -> int | None:
    spec = raw.strip().lower()
    if not spec:
        return None
    secs, prev_unit, pos = 0, 0, 0
    for match in _DURATION_PART_RE.finditer(spec):
        if spec[pos : match.start()].strip():
            return None
        pos = match.end()
        num, unit = int(match.group(1)), match.group(2)
        if unit:
            mult = _DURATION_UNITS.get(unit)
            if mult is None:
                return None
        else:
            if spec[pos:].strip() or prev_unit == 1:
                return None
            mult = 1 if prev_unit == 60 else 60
        secs += num * mult
        prev_unit = mult
    if pos != len(spec) or secs <= 0:
        return None
    return max(1, math.ceil(secs / 60))


def op_mode(domain: str = "status", action: str = "status", value: str = "") -> Any:
    dom, act = domain.lower(), action.lower()
    if dom in {"focus", "dnd"} and (mins := _parse_focus_minutes(f"{action} {value}".strip())) is not None:
        return ipc.qs_hal("mode", "focus", "on", str(mins))
    if dom in {"status", "focus", "dnd", "nightlight", "record", "recording"}:
        return ipc.qs_hal("mode", dom, act, value)
    handlers = {
        "debug": lambda: health.op_debug(act),
        "awake": lambda: _mode_awake(act),
        "battery-care": lambda: _mode_battery_care(act),
        "timer": lambda: _mode_timer(act, action, value),
        "dictation": lambda: _mode_dictation(act),
    }
    if (handler := handlers.get(dom)) is not None:
        return handler()
    raise HalError(f"unknown mode domain: {domain}")


def op_audio(action: str = "status", target: str = "", value: str = "") -> Any:
    act = action.strip()
    if act and act.lstrip("+-").isdigit():
        return ipc.qs_hal("audio", "vol", act, "")
    if act.lower() == "media":
        return op_media(target or "status", value)
    return ipc.qs_hal("audio", act or "status", target, value)


def op_media(action: str = "status", value: str = "") -> Any:
    act = (action or "").strip().lower() or "status"
    if act in _LOCKED_MEDIA_BLOCKED and (ipc.runtime_dir() / "quickshell-locked").is_file():
        raise HalError("media playback is blocked while shell is locked")
    return ipc.qs_hal("audio", "media", act, value)


def op_brightness(action: str = "status", value: str = "") -> Any:
    act = action.strip()
    if act and act.lstrip("+-").isdigit():
        return ipc.qs_hal("brightness", "step" if act[0] in "+-" else "set", act)
    return ipc.qs_hal("brightness", act or "status", value)


def op_notif(action: str = "list", target: str = "", arg: str = "") -> Any:
    return ipc.qs_hal("notifications", action, target, arg)


def _look_dump() -> dict[str, Any]:
    return ipc.run_json([ipc.libexec("apply-ui"), "--dump"])


def _look_themes() -> dict[str, Any]:
    raw = (_look_dump().get("choices") or {}).get("theme.name", [])
    themes = [
        {"value": t["value"], "label": t.get("label", t["value"]), "swatch": t.get("swatch", ""), "wallpaper": t.get("wallpaper", "")}
        if isinstance(t, dict)
        else {"value": str(t), "label": str(t), "swatch": "", "wallpaper": ""}
        for t in raw
    ]
    return {"themes": themes, "current": ipc.qs_hal("look", "status", "").get("theme")}


def _look_accent(value: str) -> dict[str, Any]:
    if not value:
        data = _look_dump()
        cur = next((v.get("value", "") for v in (data.get("values") or []) if v.get("section") == "colors" and v.get("key") == "accent_blue"), "")
        choices = [
            {"hex": c[0], "label": c[1]} if isinstance(c, list) and len(c) >= 2 else {"hex": str(c), "label": str(c)}
            for c in (data.get("choices") or {}).get("accents", [])
        ]
        return {"current": cur, "choices": choices}
    flag = "--reset=colors.accent_blue" if value == "reset" else f"--set=colors.accent_blue={value}"
    ipc.run([ipc.libexec("apply-ui"), flag], check=True)
    return {"accent": "default" if value == "reset" else value}


def _look_apply(flag: str, value: str, key: str, err_msg: str) -> dict[str, Any]:
    if not value:
        raise HalError(err_msg)
    ipc.run([ipc.libexec("apply-ui"), f"{flag}{value}"], check=True)
    return {key: value}


def _look_set_wallpaper(value: str) -> dict[str, Any]:
    if not value:
        raise HalError("wallpaper path or name required")
    ipc.run([ipc.libexec("wallpaper"), "set", value], check=True)
    return {"wallpaper": value}


def _look_wallpapers() -> dict[str, Any]:
    proc = ipc.run([ipc.libexec("wallpaper"), "list"], check=True)
    items = [line.strip() for line in proc.stdout.decode(errors="replace").splitlines() if line.strip()]
    return {"wallpapers": items, "current": ipc.qs_hal("look", "status", "").get("wallpaper")}


def op_look(action: str = "status", value: str = "") -> Any:
    handlers: dict[str, Any] = {
        "status": lambda: ipc.qs_hal("look", "status", ""),
        "dump": _look_dump,
        "themes": _look_themes,
        "theme": lambda: _look_apply("--set=theme.name=", value, "theme", "theme name required"),
        "accent": lambda: _look_accent(value),
        "wallpapers": _look_wallpapers,
        "wallpaper": lambda: _look_set_wallpaper(value),
        "set": lambda: _look_apply("--set=", value if "=" in value else "", "set", "set expects section.key=value"),
        "reset": lambda: _look_apply("--reset=", value, "reset", "reset expects section.key"),
    }
    if (handler := handlers.get(action.lower())) is not None:
        return handler()
    raise HalError(f"unknown look action: {action}")


def op_prefs(action: str = "list", key: str = "", value: str = "") -> Any:
    return ipc.qs_hal("prefs", action, key, value)


def op_weather(action: str = "status") -> Any:
    return ipc.qs_hal("weather", action)


def op_keys(filter_text: str = "") -> Any:
    return ipc.qs_hal("keybinds", filter_text)


def op_cmd(action: str = "list", target: str = "") -> Any:
    return ipc.qs_hal("commands", action, target)


def op_app(action: str = "list", target: str = "", extra: str = "") -> Any:
    act = action.lower()
    if act in {"list", "launch"}:
        return ipc.qs_hal("apps", act, target)
    if act == "defaults":
        return ipc.run_json([ipc.libexec("default-apps"), "dump"])
    if act == "default":
        if not target or not extra:
            raise HalError("default expects <role> <app.desktop>")
        ipc.run([ipc.libexec("default-apps"), "set", target, extra], check=True)
        return {"role": target, "desktop": extra}
    raise HalError(f"unknown app action: {action} (expected list|launch|defaults|default)")
