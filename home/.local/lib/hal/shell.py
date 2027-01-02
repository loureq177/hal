"""Quickshell panels, focus/timer/session modes, audio, brightness, theme, settings, and apps."""

from __future__ import annotations

import math
import re
import subprocess
import threading
from typing import Any

from hal import HalError, ipc

_LOCKED_MEDIA_BLOCKED = frozenset({"play", "toggle", "play-pause", "next", "prev", "previous", "seek"})
_DURATION_UNITS = {
    "h": 3600, "hr": 3600, "hrs": 3600, "hour": 3600, "hours": 3600,
    "m": 60, "min": 60, "mins": 60, "minute": 60, "minutes": 60,
    "s": 1, "sec": 1, "secs": 1, "second": 1, "seconds": 1,
}
_TOKEN_RE = re.compile(r"\S+")
_CHUNK_RE = re.compile(r"(\d+)([a-z]*)")
_FOCUS_ACTIONS = frozenset({"status", "off", "toggle", "dim", "wallpaper", "blocked"})


def op_panel(action: str = "status", name: str = "", mode: str = "") -> Any:
    return ipc.qs_hal("panel", action, name, mode)


def _resolve_toggle(act: str, current: bool, label: str) -> bool:
    if act in {"on", "off"}:
        return act == "on"
    if act == "toggle":
        return not current
    raise HalError(f"unknown {label} action: {act}", code=2)


def _awake_active() -> bool:
    return ipc.run(["systemctl", "--user", "is-active", "--quiet", "awake-inhibit.service"]).returncode == 0


def op_awake(action: str = "status") -> dict[str, Any]:
    act = (action or "status").strip().lower()
    is_on = _awake_active()
    if act == "status":
        return {"awake": is_on}
    if _resolve_toggle(act, is_on, "awake") != is_on:
        ipc.run([ipc.libexec("awake-toggle")], check=True)
    return {"awake": _awake_active()}


def _battery_care(act: str) -> dict[str, Any]:
    cur = ipc.qs_hal("mode", "status", "", "")
    is_on = bool(cur.get("batteryCare"))
    if act == "status":
        return {"batteryCare": is_on, "supported": bool(cur.get("batteryCareSupported"))}
    want = _resolve_toggle(act, is_on, "battery care")
    if want != is_on:
        ipc.run([ipc.libexec("battery-care"), "on" if want else "off"], check=True)
    return {"batteryCare": want}


def op_battery(action: str = "status", target: str = "") -> dict[str, Any]:
    act = (action or "status").strip().lower()
    if act == "status":
        state = ipc.qs_hal("state")
        modes = state.get("modes") or {}
        return {**(state.get("battery") or {}), "care": bool(modes.get("batteryCare")), "careSupported": bool(modes.get("batteryCareSupported"))}
    if act == "care":
        return _battery_care((target or "status").strip().lower())
    raise HalError(f"unknown battery action: {action} (expected status|care [on|off|toggle])", code=2)


def _parse_duration_chunk(low: str, prev_unit: int) -> tuple[int, int, bool] | None:
    if not re.fullmatch(r"(?:\d+[a-z]+)+(?:\d+)?", low):
        return None
    secs, unit, had_bare = 0, prev_unit, False
    for match in _CHUNK_RE.finditer(low):
        num, raw_unit = int(match.group(1)), match.group(2)
        if raw_unit:
            mult = _DURATION_UNITS.get(raw_unit)
            if mult is None:
                return None
        else:
            if unit == 1:
                return None
            mult = 1 if unit == 60 else 60
            had_bare = True
        secs += num * mult
        unit = mult
    return secs, unit, had_bare


def _consume_duration_token(
    tokens: list[re.Match[str]], idx: int, prev_unit: int, had_bare: bool
) -> tuple[str, int, int, bool, int]:
    """Return (status, added_secs, next_unit, next_bare, next_idx); status in {'next', 'stop', 'invalid', 'done'}."""
    low = tokens[idx].group(0).lower()
    if low.isdigit():
        if idx + 1 < len(tokens) and (mult := _DURATION_UNITS.get(tokens[idx + 1].group(0).lower())) is not None:
            return "next", int(low) * mult, mult, had_bare, idx + 2
        if had_bare or prev_unit == 1:
            return "invalid", 0, prev_unit, had_bare, idx
        mult = 1 if prev_unit == 60 else 60
        nxt = idx + 1
        if nxt < len(tokens) and tokens[nxt].group(0).isdigit():
            return "invalid", 0, mult, True, nxt
        return "stop", int(low) * mult, mult, True, nxt
    if (chunk := _parse_duration_chunk(low, prev_unit)) is None:
        return "done", 0, prev_unit, had_bare, idx
    c_secs, next_unit, next_bare = chunk
    nxt = idx + 1
    if next_bare and nxt < len(tokens) and tokens[nxt].group(0).isdigit():
        return "invalid", 0, next_unit, True, nxt
    return ("stop" if next_bare else "next"), c_secs, next_unit, next_bare, nxt


def parse_duration_prefix(raw: str) -> tuple[int, str, bool]:
    """Parse leading duration tokens and return (seconds, trailing_label, valid)."""
    text = (raw or "").strip()
    if not text:
        return 0, "", True
    tokens = list(_TOKEN_RE.finditer(text))
    secs, prev_unit, had_bare, i = 0, 0, False, 0
    while i < len(tokens):
        status, delta, prev_unit, had_bare, i = _consume_duration_token(tokens, i, prev_unit, had_bare)
        if status == "invalid":
            return 0, "", False
        secs += delta
        if status in {"stop", "done"}:
            break
    if i > 0 and secs <= 0:
        return 0, "", False
    rest = text[tokens[i].start() :].strip() if i < len(tokens) else ""
    return secs, rest, True


def op_timer(action: str = "status", value: str = "", *, name: str = "") -> dict[str, Any]:
    act = (action or "status").lower()
    state_file = ipc.runtime_dir() / "timer"
    if act == "status":
        cur = ipc.qs_hal("mode", "status", "", "")
        raw = state_file.read_text().strip() if state_file.is_file() else ""
        lines = raw.splitlines()
        file_name = lines[1].strip() if len(lines) > 1 else ""
        return {
            "active": bool(cur.get("timerActive")),
            "secondsLeft": int(cur.get("timerLeft") or 0),
            "name": str(cur.get("timerName") or file_name),
            "raw": raw,
        }
    if act in {"stop", "off"}:
        ipc.run([ipc.libexec("timer"), "stop"], check=True)
        return {"active": False}
    raw_spec = value if act == "set" else f"{action} {value}".strip()
    secs, trailing, ok = parse_duration_prefix(raw_spec)
    if not ok or secs <= 0:
        raise HalError("timer duration required (e.g. 25m, 90s Tea, 1h30m Roast)", code=2)
    label = (name or trailing).strip()
    argv = [ipc.libexec("timer"), f"{secs}s", *(["--name", label] if label else [])]
    ipc.run(argv, check=True)
    return {"active": True, "seconds": secs, "spec": f"{secs}s", **({"name": label} if label else {})}


def op_focus(action: str = "status", value: str = "", *, goal: str = "") -> Any:
    act = (action or "status").lower()
    if act == "status" and goal:
        act, action, value = "on", "on", ""
    if act in _FOCUS_ACTIONS:
        return ipc.qs_hal("mode", "focus", act, value)
    if act == "goal":
        clean = (goal or value).strip()
        if clean.lower() in {"clear", "off", "none"}:
            clean = ""
        return ipc.qs_hal("mode", "focus", "goal", clean)
    raw_spec = value.strip() if act == "on" else f"{action} {value}".strip()
    secs, trailing, ok = parse_duration_prefix(raw_spec)
    if not ok:
        raise HalError(f"invalid focus duration or goal: {raw_spec}", code=2)
    final_goal = (goal or trailing).strip()
    mins = max(1, math.ceil(secs / 60)) if secs > 0 else 0
    payload = f"{mins}\t{final_goal}" if final_goal else (str(mins) if mins > 0 else "")
    return ipc.qs_hal("mode", "focus", "on", payload)


def op_nightlight(action: str = "status", value: str = "") -> Any:
    return ipc.qs_hal("mode", "nightlight", (action or "status").lower(), value)


def op_record(action: str = "status", value: str = "") -> Any:
    return ipc.qs_hal("mode", "record", (action or "status").lower(), value)


def op_dictation(action: str = "status") -> dict[str, Any]:
    act = (action or "status").strip().lower()
    state_file = ipc.runtime_dir() / "dictation"
    if act == "status":
        return {"state": state_file.read_text().strip() if state_file.is_file() else "idle"}
    if act not in {"toggle", "stop", "cancel"}:
        raise HalError(f"unknown dictation action: {action} (expected status|toggle|stop|cancel)", code=2)
    proc = subprocess.Popen(
        [ipc.libexec("dictation"), *([] if act == "toggle" else [act])],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    threading.Thread(target=proc.wait, daemon=True).start()
    return {"action": act}


def _volume_stream(target: str, action: str, value: str) -> Any:
    if not target or target.lower() == "list":
        return {"streams": ipc.qs_hal("audio", "status", "", "").get("streams") or []}
    sub = action.strip().lower()
    if not sub:
        raise HalError("stream action required (expected <pct|±N>|mute|unmute|focus)", code=2)
    if sub in {"mute", "on", "off", "toggle"}:
        return ipc.qs_hal("audio", "stream-mute", target, value if sub == "mute" else sub)
    if sub == "unmute":
        return ipc.qs_hal("audio", "stream-mute", target, "off")
    if sub == "focus":
        return ipc.qs_hal("audio", "stream-focus", target, "")
    if sub in {"set", "step", "volume"}:
        return ipc.qs_hal("audio", "stream-volume", target, value)
    if sub.lstrip("+-").isdigit():
        return ipc.qs_hal("audio", "stream-volume", target, sub)
    raise HalError(f"unknown stream action: {action} (expected <pct|±N>|mute|unmute|focus)", code=2)


def _audio_endpoint(action: str, target: str, *, vol_op: str, mute_op: str, dev_op: str, dev_key: str) -> Any | None:
    act = action.strip()
    low = act.lower()
    if act.lstrip("+-").isdigit():
        return ipc.qs_hal("audio", vol_op, act, "")
    if low in {"set", "step"}:
        return ipc.qs_hal("audio", vol_op, target, "")
    if low == "mute":
        return ipc.qs_hal("audio", mute_op, target, "")
    if low == "unmute":
        return ipc.qs_hal("audio", mute_op, "off", "")
    if low == "device":
        if not target or target.lower() in {"list", "status"}:
            return {"devices": ipc.qs_hal("audio", "status", "", "").get(dev_key) or []}
        return ipc.qs_hal("audio", dev_op, target, "")
    return None


def op_volume(action: str = "status", target: str = "", value: str = "", extra: str = "") -> Any:
    low = (action or "status").strip().lower()
    if low == "status":
        snap = ipc.qs_hal("audio", "status", "", "")
        return {"volume": snap.get("volume"), "muted": snap.get("muted"), "devices": snap.get("sinks") or [], "streams": snap.get("streams") or []}
    if low == "stream":
        return _volume_stream(target, value, extra)
    if (res := _audio_endpoint(action, target, vol_op="vol", mute_op="mute", dev_op="sink", dev_key="sinks")) is not None:
        return res
    raise HalError(f"unknown volume action: {action} (expected status|<pct>|±N|mute|unmute|device|stream)", code=2)


def op_microphone(action: str = "status", target: str = "") -> Any:
    low = (action or "status").strip().lower()
    if low == "status":
        snap = ipc.qs_hal("audio", "status", "", "")
        return {"volume": snap.get("inputVolume"), "muted": snap.get("inputMuted"), "inUse": snap.get("micInUse"), "mutedForCall": snap.get("mutedForCall"), "devices": snap.get("sources") or []}
    if low == "call-mute":
        return ipc.qs_hal("audio", "call-mute", target, "")
    if (res := _audio_endpoint(action, target, vol_op="mic", mute_op="mic-mute", dev_op="source", dev_key="sources")) is not None:
        return res
    raise HalError(f"unknown microphone action: {action} (expected status|<pct>|±N|mute|unmute|call-mute|device)", code=2)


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


def op_notifications(action: str = "list", target: str = "", arg: str = "") -> Any:
    return ipc.qs_hal("notifications", action, target, arg)


def _theme_dump() -> dict[str, Any]:
    return ipc.run_json([ipc.libexec("apply-ui"), "--dump"])


def _theme_list() -> dict[str, Any]:
    raw = (_theme_dump().get("choices") or {}).get("theme.name", [])
    themes = [
        {"value": t["value"], "label": t.get("label", t["value"]), "swatch": t.get("swatch", ""), "wallpaper": t.get("wallpaper", "")}
        if isinstance(t, dict)
        else {"value": str(t), "label": str(t), "swatch": "", "wallpaper": ""}
        for t in raw
    ]
    return {"themes": themes, "current": ipc.qs_hal("look", "status", "").get("theme")}


def _theme_accent(value: str) -> dict[str, Any]:
    if not value:
        data = _theme_dump()
        cur = next((v.get("value", "") for v in (data.get("values") or []) if v.get("section") == "colors" and v.get("key") == "accent_blue"), "")
        choices = [
            {"hex": c[0], "label": c[1]} if isinstance(c, list) and len(c) >= 2 else {"hex": str(c), "label": str(c)}
            for c in (data.get("choices") or {}).get("accents", [])
        ]
        return {"current": cur, "choices": choices}
    flag = "--reset=colors.accent_blue" if value == "reset" else f"--set=colors.accent_blue={value}"
    ipc.run([ipc.libexec("apply-ui"), flag], check=True)
    return {"accent": "default" if value == "reset" else value}


def _theme_apply_flag(flag: str, value: str, key: str, err_msg: str) -> dict[str, Any]:
    if not value:
        raise HalError(err_msg, code=2)
    ipc.run([ipc.libexec("apply-ui"), f"{flag}{value}"], check=True)
    return {key: value}


def op_theme(action: str = "status", target: str = "", extra: tuple[str, ...] = ()) -> Any:
    act = (action or "status").strip()
    low = act.lower()
    if low == "status":
        return ipc.qs_hal("look", "status", "")
    if low == "list":
        return _theme_list()
    if low == "dump":
        return _theme_dump()
    if low == "accent":
        return _theme_accent(target)
    if low == "set":
        return _theme_apply_flag("--set=", target if "=" in target else "", "set", "set expects section.key=value")
    if low == "reset":
        return _theme_apply_flag("--reset=", target, "reset", "reset expects section.key")
    if low == "apply":
        out = ipc.run([ipc.libexec("apply-ui"), *([target] if target else []), *extra], check=True).stdout.decode(errors="replace").strip()
        return {"applied": True, **({"output": out} if out else {})}
    return _theme_apply_flag("--set=theme.name=", act, "theme", "theme name required")


def op_wallpaper(action: str = "status", target: str = "") -> dict[str, Any]:
    act = (action or "status").strip()
    low = act.lower()
    if low in {"status", "list"}:
        items = [ln.strip() for ln in ipc.run([ipc.libexec("wallpaper"), "list"], check=True).stdout.decode(errors="replace").splitlines() if ln.strip()]
        try:
            cur = ipc.qs_hal("look", "status", "").get("wallpaper")
        except HalError:
            cur = None
        return {"current": cur, "wallpapers": items}
    if low in {"init", "thumbs"}:
        out = ipc.run([ipc.libexec("wallpaper"), low], check=True).stdout.decode(errors="replace").strip()
        return {"action": low, **({"output": out} if out else {"ok": True})}
    chosen = target if low == "set" else act
    if not chosen:
        raise HalError("wallpaper path or name required", code=2)
    ipc.run([ipc.libexec("wallpaper"), "set", chosen], check=True)
    return {"wallpaper": chosen}


def op_settings(action: str = "list", key: str = "", value: str = "") -> Any:
    return ipc.qs_hal("prefs", action, key, value)


def op_weather(action: str = "status") -> Any:
    return ipc.qs_hal("weather", action)


def op_keys(filter_text: str = "") -> Any:
    return ipc.qs_hal("keybinds", filter_text)


def op_apps(action: str = "list", target: str = "", extra: str = "", *, apply_args: tuple[str, ...] = ()) -> Any:
    act = (action or "list").lower()
    if act in {"list", "launch"}:
        return ipc.qs_hal("apps", act, target)
    if act == "defaults":
        return ipc.run_json([ipc.libexec("default-apps"), "dump"])
    if act == "default":
        if not target or not extra:
            raise HalError("default expects <role> <app.desktop>", code=2)
        ipc.run([ipc.libexec("default-apps"), "set", target, extra], check=True)
        return {"role": target, "desktop": extra}
    if act == "apply":
        out = ipc.run([ipc.libexec("apply-apps"), *apply_args], check=True).stdout.decode(errors="replace").strip()
        return {"applied": True, **({"output": out} if out else {})}
    raise HalError(f"unknown apps action: {action} (expected list|launch|defaults|default|apply)", code=2)
