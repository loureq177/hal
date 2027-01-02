"""Command catalog, concise help rendering, and zsh completion helpers for hal."""

from __future__ import annotations

from pathlib import Path
from typing import Any, NamedTuple

from hal import HalError, ipc
from hal.fmt import Style


class CmdSpec(NamedTuple):
    name: str
    usage: str
    summary: str


# Direct bash-dispatched libexec tools (kept in sync with home/.local/bin/hal).
LIBEXEC_PASSTHROUGH: dict[str, tuple[str, str, list[str]]] = {
    "update": ("sysupdate", "Update hal, Arch, Flatpak, firmware, Neovim, uv & zsh", []),
    "cleanup": ("sysclean", "Clean caches, orphans, logs, clipboard & trash", []),
    "bench": ("bench-anim", "Measure Quickshell panel animation latency & frame pacing", []),
}

COMMANDS: tuple[CmdSpec, ...] = (
    # System
    CmdSpec("state", "hal state", "Full live snapshot of shell & Hyprland"),
    CmdSpec("health", "hal health", "Check Hyprland, Lua, Quickshell IPC, runtime logs, monitors & systemd"),
    CmdSpec("reload", "hal reload [quickshell|hyprland|all]", "Reload Quickshell, Hyprland, or both"),
    CmdSpec("update", "hal update [--self]", "Update hal, Arch, Flatpak, firmware, Neovim, uv & zsh"),
    CmdSpec("cleanup", "hal cleanup [--auto] [--all]", "Clean caches, orphans, logs, clipboard & trash"),
    # Audio, Display & Appearance
    CmdSpec("volume", "hal volume [status|<PCT>|±N|mute [on|off|toggle]|unmute|device [TARGET]|stream [TARGET <PCT|±N|mute|unmute|focus>]]", "Speaker volume, mute, output devices & per-app streams"),
    CmdSpec("microphone", "hal microphone [status|<PCT>|±N|mute [on|off|toggle]|unmute|call-mute [on|off|toggle]|device [TARGET]]", "Microphone level, mute & input devices"),
    CmdSpec("media", "hal media [status|play|pause|toggle|next|prev|seek <SEC>]", "MPRIS playback controls"),
    CmdSpec("brightness", "hal brightness [status|set|step|<PCT>|±N]", "Display backlight level"),
    CmdSpec("theme", "hal theme [status|list|<NAME>|accent [<HEX>|reset]|set <KEY=VAL>|reset <KEY>|dump|apply [ARGS...]]", "Color theme, accent & ui.toml tokens"),
    CmdSpec("wallpaper", "hal wallpaper [status|list|<PATH|NAME>|set <PATH|NAME>|init|thumbs]", "Desktop wallpaper & thumbnails"),
    # Capture & Input
    CmdSpec("screenshot", "hal screenshot [screen|window [SEL]|region|fullscreen] [--monitor M|--geom G|--window W|--output P|--clipboard]", "Take a screenshot (interactive or non-blocking)"),
    CmdSpec("record", "hal record [status|start|stop|audio <on|off>|mic <on|off>|cam <on|off>]", "Screen recording controls"),
    CmdSpec("ocr", "hal ocr [screen|window [SEL]|region] [--monitor M|--geom G|--window W|--lang L|--clipboard]", "Extract text from the screen (interactive or non-blocking)"),
    CmdSpec("dictation", "hal dictation [status|toggle|stop|cancel]", "Voice dictation controls"),
    # Focus & Session
    CmdSpec("focus", "hal focus [status|on|off|toggle|<DUR> [GOAL]|<GOAL>|goal <TEXT|clear>|dim <on|off>|wallpaper <on|off>]", "Focus / Do Not Disturb mode"),
    CmdSpec("timer", "hal timer [status|<DUR> [NAME]|set <DUR> [NAME]|stop]", "Countdown timer"),
    CmdSpec("nightlight", "hal nightlight [status|on|off|toggle|kelvin <2500-5500>|schedule <START,END>]", "Warm screen color temperature"),
    CmdSpec("awake", "hal awake [status|on|off|toggle]", "Keep system awake (inhibit idle & sleep)"),
    CmdSpec("battery", "hal battery [status|care [status|on|off|toggle]]", "Battery status & charge-limit care"),
    CmdSpec("lock", "hal lock", "Lock the screen"),
    CmdSpec("power", "hal power [status|cancel|lock|suspend|logout|reboot|poweroff] [--confirm] [--when-done] [--no-lock]", "Session, deferred power & sleep blockers"),
    # Desktop & Layout
    CmdSpec("panel", "hal panel [status|open|close|toggle|back] [NAME] [MODE]", "Control Quickshell panels"),
    CmdSpec("network", "hal network [status|wifi|bluetooth|dns|tailscale|vpn] [ACT] [TARGET]", "Wi-Fi, Bluetooth, DNS, Tailscale & VPN"),
    CmdSpec("notifications", "hal notifications [list|dismiss|dismiss-app|activate|invoke|clear] [ARGS...]", "Manage desktop notifications"),
    CmdSpec("clipboard", "hal clipboard [list [N]|get [ID]|copy <TEXT>|wipe]", "Clipboard history"),
    CmdSpec("window", "hal window [list|active|focus|close|float|pin|center|swap|fullscreen|move|resize] [ARGS...]", "Manage Hyprland windows"),
    CmdSpec("workspace", "hal workspace [list|focus|step|special] [ARGS...]", "Switch workspaces & specials"),
    CmdSpec("monitor", "hal monitor [list|layout|dpms|disable|enable|reload] [ARGS...]", "Inspect monitors, disable/enable & DPMS"),
    CmdSpec("settings", "hal settings [list|get|set|reset|hidden-apps|hide-app|unhide-app] [ARGS...]", "Quickshell settings"),
    CmdSpec("apps", "hal apps [list|launch|defaults|default|apply] [ARGS...]", "Desktop apps, default roles & apps.toml"),
    CmdSpec("agents", "hal agents [status|list|set <ID> <working|needs-you|done> [SUMMARY] [--name N] [--target T]|remove <ID>|clear [done|all]]", "AI-Agent Attention Queue status"),
    CmdSpec("keys", "hal keys [FILTER]", "Search Hyprland & shell keybinds"),
    CmdSpec("weather", "hal weather [status|refresh]", "Local weather forecast"),
    # Developer
    CmdSpec("sandbox", "hal sandbox <start|stop|status|list|exec|capture|peek|smoke> [ARGS...]", "Isolated headless Hyprland + Quickshell agent sandbox"),
    CmdSpec("bench", "hal bench [--panels [LIST]] [--monitor M] [--duration-ms N] [--budget-ms N] [--json]", "Measure Quickshell panel animation latency & frame pacing"),
    CmdSpec("debug", "hal debug [status|on|off|toggle|log|scan|clear|visualize [changes|overdraw|batches|off]]", "Track runtime errors or toggle Qt scenegraph repaint highlight"),
    CmdSpec("run", "hal run [--who NAME] [--why REASON] -- <CMD...>", "Run a command while holding a sleep inhibitor"),
)
COMMAND_BY_NAME: dict[str, CmdSpec] = {cmd.name: cmd for cmd in COMMANDS}

_HELP_GROUPS: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("System", ("state", "health", "reload", "update", "cleanup")),
    ("Audio, Display & Appearance", ("volume", "microphone", "media", "brightness", "theme", "wallpaper")),
    ("Capture & Input", ("screenshot", "record", "ocr", "dictation")),
    ("Focus & Session", ("focus", "timer", "nightlight", "awake", "battery", "lock", "power")),
    (
        "Desktop & Layout",
        ("panel", "network", "notifications", "clipboard", "window", "workspace", "monitor", "settings", "apps", "agents", "keys", "weather"),
    ),
    ("Developer", ("sandbox", "bench", "debug", "run")),
)


def resolve_command(raw: str) -> str:
    return raw.lower()


def _command_entries() -> list[tuple[str, str]]:
    return [(cmd.name, cmd.summary) for cmd in COMMANDS] + [("help", "Show help for a command")]


def _format_rows(pairs: list[tuple[str, str]], style: Style, width: int) -> list[str]:
    return [f"  {style.literal}{label}{style.reset}{' ' * max(2, width - len(label))}{desc}" for label, desc in pairs]


def render_main_help(style: Style) -> str:
    width = max(len(cmd.name) for cmd in COMMANDS) + 2
    lines = [
        "Unified CLI for your Hyprland + Quickshell desktop",
        "",
        f"{style.header}Usage:{style.reset} {style.literal}hal{style.reset} [OPTIONS] <COMMAND>",
        "",
        f"{style.header}Options:{style.reset}",
        f"  {style.literal}-j, --json{style.reset}                Output raw JSON",
        f"  {style.literal}    --color <WHEN>{style.reset}        Coloring (auto, always, never)",
        f"  {style.literal}    --list{style.reset}                List commands",
        f"  {style.literal}    --completions [SHELL]{style.reset} Print shell completion script (zsh)",
        f"  {style.literal}-V, --version{style.reset}             Print version",
        f"  {style.literal}-h, --help{style.reset}                Print help (or 'hal help <command>')",
    ]
    for title, names in _HELP_GROUPS:
        pairs = [(COMMAND_BY_NAME[n].name, COMMAND_BY_NAME[n].summary) for n in names]
        lines.extend(["", f"{style.header}{title}:{style.reset}", *_format_rows(pairs, style, width)])
    return "\n".join(lines) + "\n"


def render_target_help(raw: str, style: Style) -> str | None:
    target = resolve_command(raw)
    if target == "help":
        return render_main_help(style)
    if cmd := COMMAND_BY_NAME.get(target):
        return f"{cmd.summary}\n\n{style.header}Usage:{style.reset} {cmd.usage}\n"
    return None


def render_list(style: Style) -> str:
    width = max(len(cmd.name) for cmd in COMMANDS) + 2
    lines = [f"{style.header}Commands:{style.reset}"]
    lines.extend(_format_rows([(cmd.name, cmd.summary) for cmd in COMMANDS], style, width))
    return "\n".join(lines) + "\n"


def read_zsh_completion() -> str:
    prefix = Path(__file__).resolve().parents[2]
    for candidate in (prefix / "share/zsh/completions/_hal", Path.home() / ".local/share/zsh/completions/_hal"):
        if candidate.is_file():
            return candidate.read_text(encoding="utf-8")
    raise HalError("zsh completion file not found: share/zsh/completions/_hal")


def _esc(val: str) -> str:
    return val.replace(":", r"\:").replace("\n", " ")


def _complete_audio(topic: str) -> list[str]:
    audio = ipc.qs_hal("audio", "status", "", "", timeout=1.5)
    if topic == "streams":
        return [f"{_esc(str(x.get('title')))}:{x.get('volume', 0)}%" for x in (audio.get("streams") or [])]
    return [f"{x.get('id')}:{_esc(str(x.get('label')))}" for x in (audio.get(topic) or [])]


def _complete_apply_ui(kind: str) -> list[str]:
    choices = (ipc.run_json([ipc.libexec("apply-ui"), "--dump"], timeout=2.0) or {}).get("choices") or {}
    if kind == "themes":
        return [
            f"{_esc(str(t['value']))}:{_esc(str(t.get('label', '')))}" if isinstance(t, dict) else f"{_esc(str(t))}:theme"
            for t in choices.get("theme.name", [])
        ]
    return ["reset:Reset accent to theme default"] + [
        f"{_esc(str(a[0]))}:{_esc(str(a[1]))}" if isinstance(a, list) and len(a) >= 2 else f"{_esc(str(a))}:accent"
        for a in choices.get("accents", [])
    ]


_STATIC_TOPICS: dict[str, list[str]] = {
    "panels": ["launcher:Launcher", "actions:Quick settings", "notifications:Notifications", "weather:Weather", "agents:AI-Agent queue", "look:Theme & wallpaper", "power:Power menu"],
}

_TOPIC_COMPLETERS: dict[str, Any] = {
    "commands": lambda: [f"{_esc(name)}:{_esc(desc)}" for name, desc in _command_entries()],
    "windows": lambda: [f"{_esc(str(c.get('class') or c.get('address')))}:{_esc(str(c.get('title') or '')[:50])}" for c in (ipc.hypr_json("clients", timeout=1.5) or []) if c.get("mapped")],
    "monitors": lambda: [f"{_esc(str(m.get('name')))}:{m.get('width')}x{m.get('height')}" for m in (ipc.hypr_json("monitors", timeout=1.5) or []) if m.get("name")],
    "workspaces": lambda: [f"{_esc(str(w.get('name')))}:monitor {w.get('monitor')}" for w in (ipc.hypr_json("workspaces", timeout=1.5) or []) if w.get("name")],
    "specials": lambda: [f"{_esc(str(sp))}:special" for sp in (ipc.qs_hal("special", "list", "", "", timeout=1.5).get("open") or [])],
    "streams": lambda: _complete_audio("streams"),
    "output-devices": lambda: _complete_audio("sinks"),
    "input-devices": lambda: _complete_audio("sources"),
    "themes": lambda: _complete_apply_ui("themes"),
    "accents": lambda: _complete_apply_ui("accents"),
    "wallpapers": lambda: [f"{_esc(Path(ln.strip()).name)}:{_esc(ln.strip())}" for ln in ipc.run([ipc.libexec("wallpaper"), "list"], timeout=2.0).stdout.decode(errors="replace").splitlines() if ln.strip()],
    "settings": lambda: [f"{_esc(key)}:{_esc(str(val))}" for key, val in ipc.qs_hal("prefs", "list", "", "", timeout=1.5).items()],
    "notifications": lambda: [f"{n.get('id')}:{_esc(str(n.get('app')) + ' — ' + str(n.get('summary')))}" for n in (ipc.qs_hal("notifications", "list", "", "", timeout=1.5).get("items") or [])],
    "bluetooth": lambda: [f"{_esc(str(d.get('name') or d.get('address')))}:{_esc(str(d.get('address')))}" for d in (ipc.qs_hal("net", "bluetooth", "list", "", timeout=1.5).get("devices") or [])],
    "apps": lambda: [f"{_esc(str(a.get('id')))}:{_esc(str(a.get('name')))}" for a in (ipc.qs_hal("apps", "list", "", timeout=1.5).get("items") or [])],
}


def complete_topic(topic: str) -> list[str]:
    if topic in _STATIC_TOPICS:
        return list(_STATIC_TOPICS[topic])
    completer = _TOPIC_COMPLETERS.get(topic)
    if completer is None:
        return []
    try:
        return completer()
    except (HalError, OSError, ValueError, KeyError, TypeError):
        return []
