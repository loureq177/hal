"""Minimal ANSI styling and human-readable formatters for hal CLI output."""

from __future__ import annotations

import json
import os
import sys
from typing import Any

_ANSI_CODES: dict[str, str] = {
    "bold": "\033[1m",
    "dim": "\033[2m",
    "green": "\033[32m",
    "yellow": "\033[33m",
    "red": "\033[31m",
    "cyan": "\033[36m",
    "header": "\033[1;32m",
    "literal": "\033[1;36m",
    "error": "\033[1;31m",
    "ok": "\033[1;32m",
    "reset": "\033[0m",
}


class Style:
    bold: str
    dim: str
    green: str
    yellow: str
    red: str
    cyan: str
    header: str
    literal: str
    error: str
    ok: str
    reset: str

    def __init__(self, mode: str = "auto", *, stream: Any = None) -> None:
        target = stream if stream is not None else sys.stdout
        if mode == "always":
            enabled = True
        elif mode == "never" or os.environ.get("NO_COLOR"):
            enabled = False
        else:
            enabled = bool(getattr(target, "isatty", lambda: False)())
        self.enabled = enabled
        for name, code in _ANSI_CODES.items():
            setattr(self, name, code if enabled else "")

    def bar(self, percent: int | float, width: int = 10, *, muted: bool = False) -> str:
        filled = round(max(0, min(100, round(percent))) / 100 * width)
        color = self.dim if muted else self.cyan
        return f"{color}{'━' * filled}{self.dim}{'─' * (width - filled)}{self.reset}"


def _row(style: Style, label: str, text: str) -> str:
    return f"{style.literal}{label}{style.reset}{' ' * max(1, 14 - len(label))}{text}"


def _active_mode_labels(modes: dict[str, Any]) -> list[str]:
    focus_goal = str(modes.get("focusGoal") or "").strip()
    timer_name = str(modes.get("timerName") or "").strip()
    timer_detail = f"{timer_name}, {modes.get('timerLeft')}s" if timer_name else f"{modes.get('timerLeft')}s"
    entries = (
        (modes.get("focus"), f"focus({focus_goal})" if focus_goal else "focus"),
        (modes.get("nightLight"), f"nightlight({modes.get('nightLightKelvin')}K)"),
        (modes.get("awake"), "awake"),
        (modes.get("batteryCare"), "battery care"),
        (modes.get("timerActive"), f"timer({timer_detail})"),
        (modes.get("recording"), "recording"),
        (modes.get("dictation"), f"dictation({modes.get('dictation')})"),
        (modes.get("debug"), "debug"),
        (modes.get("sandbox"), "sandbox"),
    )
    return [label for flag, label in entries if flag]


def _fmt_shell_state(shell_data: dict[str, Any], style: Style) -> list[str]:
    panel = shell_data.get("panel") or {}
    power = shell_data.get("power") or {}
    audio = shell_data.get("audio") or {}
    brightness = shell_data.get("brightness") or {}
    battery = shell_data.get("battery") or {}
    net = (shell_data.get("system") or {}).get("net") or {}
    look = shell_data.get("look") or {}
    notifs = shell_data.get("notifications") or {}

    mode_suffix = f" ({panel['mode']})" if panel.get("active") and panel.get("mode") else ""
    active_modes = _active_mode_labels(shell_data.get("modes") or {})
    volume = audio.get("volume", 0)
    lines = [_row(style, "panel", f"{panel.get('active') or 'none'}{mode_suffix}{' [locked]' if panel.get('locked') else ''}")]
    if power.get("pending"):
        wait_suffix = f" (waiting for {power['summary']})" if power.get("summary") else ""
        lines.append(_row(style, "power", f"{style.yellow}{power.get('label') or power.get('pending')}{style.reset}{wait_suffix}"))
    lines.append(_row(style, "modes", ", ".join(active_modes) if active_modes else "default"))
    lines.append(
        _row(
            style,
            "volume",
            f"{style.bar(volume, muted=bool(audio.get('muted')))} {volume}%{' (muted)' if audio.get('muted') else ''}"
            f" · microphone {audio.get('inputVolume', '?')}%{' (muted)' if audio.get('inputMuted') else ''}",
        )
    )
    if brightness.get("available"):
        lines.append(
            _row(
                style,
                "display",
                f"{style.bar(brightness.get('percent', 0))} {brightness.get('percent')}% · {style.bold}{look.get('theme') or '?'}{style.reset} · {look.get('wallpaperName') or ''}",
            )
        )
    if battery.get("present"):
        lines.append(_row(style, "battery", f"{style.bar(battery.get('percent', 0))} {battery.get('percent')}% ({battery.get('status')})"))
    bt = ", ".join(d.get("name", "") for d in (net.get("btConnected") or [])) or net.get("btStatus") or ("on" if net.get("btEnabled") else "off")
    lines.append(_row(style, "network", f"wifi {net.get('wifiStatus')} · bluetooth {bt}"))
    lines.append(_row(style, "notifications", f"{notifs.get('count', 0)} in history ({notifs.get('toastsCount', 0)} active)"))
    return lines


def _fmt_state(data: dict[str, Any], style: Style) -> str:
    shell_data, hypr_data = data.get("shell") or {}, data.get("hyprland") or {}
    lines = _fmt_shell_state(shell_data, style) if isinstance(shell_data, dict) and "error" not in shell_data else []
    if active_win := hypr_data.get("activeWindow"):
        title = str(active_win.get("title") or "")[:64]
        lines.append(_row(style, "window", f"{active_win.get('class')} — {title} {style.dim}[ws {active_win.get('workspace')}]{style.reset}"))
    if monitors := hypr_data.get("monitors") or []:
        mon_txt = ", ".join(
            f"{m['name']}@{m['x']}x{m['y']}{'*' if m.get('focused') else ''}{'(off)' if not m.get('dpms') else ''}"
            for m in monitors
        )
        badge = f"{style.green}ok{style.reset}" if (hypr_data.get("monitorLayout") or {}).get("valid") else f"{style.red}invalid{style.reset}"
        lines.append(_row(style, "monitors", f"{mon_txt} [{badge}]"))
    return "\n".join(lines)


def _fmt_health(data: dict[str, Any], style: Style) -> str:
    runtime = data.get("runtimeErrors") or {}
    source = runtime.get("source")
    if data.get("healthy"):
        extra = (
            f" {style.dim}(runtime {source}: {runtime.get('errors', 0)} err, {runtime.get('warnings', 0)} warn){style.reset}"
            if source and source != "none"
            else ""
        )
        return f"{style.ok}✓ healthy{style.reset} — Hyprland, Lua, Quickshell IPC, runtime logs, monitors, and user units clean{extra}"
    issues = data.get("issues") or []
    return "\n".join([f"{style.error}✗ {len(issues)} issue(s):{style.reset}", *(f"  • {issue}" for issue in issues)])


_NOISY_TABLE_KEYS = frozenset({"dbusName", "canSeek", "canControl", "ready", "sinkId", "sourceId"})
_MAX_CELL = 52


def _truncate(text: str, limit: int = _MAX_CELL) -> str:
    return text if len(text) <= limit else text[: limit - 1] + "…"


def _fmt_scalar(value: Any, style: Style) -> str:
    if isinstance(value, bool):
        return f"{style.green}on{style.reset}" if value else f"{style.dim}off{style.reset}"
    if value is None:
        return f"{style.dim}—{style.reset}"
    if isinstance(value, list):
        return ", ".join(_truncate(str(v), 32) for v in value) if value else f"{style.dim}(none){style.reset}"
    if isinstance(value, dict):
        parts = [f"{k}={v}" for k, v in value.items() if v not in ("", None, [], {})]
        return _truncate(", ".join(parts)) if parts else f"{style.dim}(none){style.reset}"
    return _truncate(str(value))


def _visible_len(text: str, style: Style) -> int:
    if not style.enabled:
        return len(text)
    out, i = 0, 0
    while i < len(text):
        if text[i] == "\033" and i + 1 < len(text) and text[i + 1] == "[":
            end = text.find("m", i + 2)
            i = (end + 1) if end != -1 else i + 1
            continue
        out += 1
        i += 1
    return out


def _pad(text: str, width: int, style: Style) -> str:
    return text + " " * max(0, width - _visible_len(text, style))


def _table_columns(rows: list[dict[str, Any]]) -> list[str]:
    cols: list[str] = []
    for row in rows:
        for k, v in row.items():
            if k in _NOISY_TABLE_KEYS or k in cols:
                continue
            if v not in ("", None, [], {}, False):
                cols.append(k)
    if not cols:
        cols = [k for k in rows[0] if k not in _NOISY_TABLE_KEYS]
    return cols[:6]


def _fmt_rows(rows: list[Any], style: Style, indent: str = "") -> str:
    if not rows:
        return f"{indent}{style.dim}(none){style.reset}"
    if not all(isinstance(row, dict) for row in rows):
        return "\n".join(f"{indent}{row}" for row in rows)
    cols = _table_columns(rows)
    if not cols:
        return f"{indent}{style.dim}(none){style.reset}"
    header = [f"{style.dim}{c}{style.reset}" for c in cols]
    body = [[_fmt_scalar(row.get(c), style) for c in cols] for row in rows]
    widths = [max(_visible_len(cell, style) for cell in [header[i], *(r[i] for r in body)]) for i in range(len(cols))]
    lines = [indent + "  ".join(_pad(header[i], widths[i], style) for i in range(len(cols))).rstrip()]
    for r in body:
        lines.append(indent + "  ".join(_pad(r[i], widths[i], style) for i in range(len(cols))).rstrip())
    return "\n".join(lines)


def _fmt_kv_block(data: dict[str, Any], style: Style, indent: str = "") -> str:
    scalars: list[tuple[str, Any]] = []
    sections: list[tuple[str, Any]] = []
    for key, val in data.items():
        if (isinstance(val, dict) and val) or (isinstance(val, list) and val and (isinstance(val[0], dict) or len(val) > 4)):
            sections.append((key, val))
        else:
            scalars.append((key, val))

    blocks: list[str] = []
    if scalars:
        width = max(len(str(k)) for k, _ in scalars) + 2
        blocks.append("\n".join(f"{indent}{style.literal}{k:<{width}}{style.reset}{_fmt_scalar(v, style)}" for k, v in scalars))
    for key, val in sections:
        if isinstance(val, dict):
            blocks.append(f"{indent}{style.header}{key}{style.reset}\n{_fmt_kv_block(val, style, indent + '  ')}")
        elif isinstance(val, list) and val and isinstance(val[0], dict):
            blocks.append(f"{indent}{style.header}{key} ({len(val)}){style.reset}\n{_fmt_rows(val, style, indent + '  ')}")
        else:
            items = "\n".join(f"{indent}  • {item}" for item in val)
            blocks.append(f"{indent}{style.header}{key} ({len(val)}){style.reset}\n{items}")
    return "\n\n".join(blocks) if blocks else f"{indent}{style.dim}(empty){style.reset}"


def _fmt_generic(data: Any, style: Style) -> str:
    if isinstance(data, list):
        return _fmt_rows(data, style)
    if not isinstance(data, dict):
        return str(data)
    if "output" in data and len(data) <= 2 and isinstance(data["output"], str):
        return data["output"]
    if "text" in data and set(data) <= {"id", "text", "lang", "chars", "window"}:
        return str(data["text"])
    if "path" in data and "bytes" in data:
        return f"{style.ok}✓{style.reset} saved {style.literal}{data['path']}{style.reset} {style.dim}({data['bytes'] / 1024:.1f} KiB){style.reset}"
    return _fmt_kv_block(data, style)


def format_alert_line(alert: dict[str, Any]) -> str:
    sev, src = str(alert.get("severity") or "error"), str(alert.get("source") or "shell")
    loc = f" @ {alert['location']}" if alert.get("location") else ""
    cnt = f" (×{alert['count']})" if int(alert.get("count") or 1) > 1 else ""
    return f"[{src}:{sev}{loc}] {alert.get('message') or ''}{cnt}"


def print_alerts(alerts: list[dict[str, Any]], color_mode: str = "auto") -> None:
    if not alerts:
        return
    style = Style(color_mode, stream=sys.stderr)
    color = style.error if any(alert.get("severity") == "error" for alert in alerts) else style.yellow
    print(f"{color}alert:{style.reset} {len(alerts)} live issue(s) detected:", file=sys.stderr)
    for alert in alerts:
        print(f"  • {format_alert_line(alert)}", file=sys.stderr)


def print_result(cmd: str, data: Any, as_json: bool, color_mode: str = "auto") -> None:
    if as_json:
        print(json.dumps(data, indent=2))
        return
    style = Style(color_mode)
    if cmd == "state" and isinstance(data, dict):
        print(_fmt_state(data, style))
    elif cmd == "health" and isinstance(data, dict):
        print(_fmt_health(data, style))
    else:
        print(_fmt_generic(data, style))
