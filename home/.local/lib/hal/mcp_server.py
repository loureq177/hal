"""Decoupled, self-steering FastMCP stdio server for the HAL desktop."""

from __future__ import annotations

import asyncio
import json
import sys
import threading
from typing import Any, Literal

from fastmcp import Context, FastMCP
from fastmcp.exceptions import ToolError
from mcp.types import ToolAnnotations

from hal import VERSION, HalError, agents, health, hypr, now, shell, system
from hal.fmt import format_alert_line

MCP_INSTRUCTIONS = """\
You are connected to HAL, a live Hyprland + Quickshell Linux desktop control and diagnostics server.

Workflow:
- Start with `hal_state` for a full live desktop snapshot, or `hal_health` for one-shot diagnostics
  (Hyprland config errors, Lua callback errors, Quickshell IPC, live QML/JS runtime errors folded
  from shell-debug, monitor overlap/gap validity, and failed user systemd units).
- Prefer these structured `hal_*` tools over shelling out to `hyprctl`, `qs`, `pactl`, `playerctl`,
  `grim`, or `cliphist`.
- Read-only live snapshots are also exposed as resources: `hal://state` and `hal://health`.

Live Error Feedback:
- Every `hal_*` tool automatically checks for active Hyprland config/Lua errors and newly
  emitted `shell-debug` runtime errors/warnings, attaching an `alerts` list to the response (and
  sending MCP error/warning log notifications) whenever issues appear.
- When any tool response includes `alerts`, resolve those live errors before concluding your task.

Rules & Conventions:
- Window selectors accept a `0x...` hex address, a window class substring, or a title substring;
  pass an empty string to target the currently focused window.
- Never pass `confirm=true` on destructive `hal_power` actions (`suspend`, `logout`, `reboot`,
  `poweroff`) unless the user explicitly asked for that action.
- For visual or UI verification: prefer `hal sandbox` (`start` / `exec` / `capture` / `stop`) so
  live UI tests run in an isolated headless Hyprland + Quickshell session without disturbing the
  user's desktop (works even while the host desktop is locked; the user can peek live via the bar
  icon or `SUPER + SHIFT + A`). On the host desktop, open/toggle panels with `hal_panel`, capture
  PNGs or OCR text with `hal_capture`, and confirm zero runtime/Lua/QML regressions with
  `hal_health`. Keep live desktop captures strictly local in chat — never upload them to public
  PRs, issues, or gists.
"""

_READ_ONLY = ToolAnnotations(readOnlyHint=True, destructiveHint=False, idempotentHint=True, openWorldHint=False)
_MUTATING = ToolAnnotations(readOnlyHint=False, destructiveHint=False, openWorldHint=False)
_DESTRUCTIVE = ToolAnnotations(readOnlyHint=False, destructiveHint=True, openWorldHint=False)
_SYSTEM_READ_ACTIONS = frozenset({"status", "list", "info", "get", "defaults", "hidden-apps", "log", "scan", "battery", "updates"})
ALERT_SETTLE_SEC = 0.15

mcp = FastMCP(name="hal", instructions=MCP_INSTRUCTIONS, version=VERSION)
_alert_lock = threading.Lock()
_alert_cursor = health.AlertCursor(from_end=True)


def reset_alert_cursor() -> None:
    with _alert_lock:
        _alert_cursor.sync_to_end()


def _call(fn: Any, *args: Any, **kwargs: Any) -> Any:
    try:
        return fn(*args, **kwargs)
    except (HalError, ValueError, OSError, KeyError, TypeError, json.JSONDecodeError) as exc:
        raise ToolError(str(exc)) from exc


async def _emit_mcp_alerts(ctx: Context | None, alerts: list[dict[str, Any]]) -> None:
    if not alerts or ctx is None or ctx.request_context is None:
        return
    summary = "; ".join(format_alert_line(alert) for alert in alerts)
    try:
        if health.has_error_alerts(alerts):
            await ctx.error(f"HAL live error(s): {summary}")
        else:
            await ctx.warning(f"HAL live warning(s): {summary}")
    except (RuntimeError, ValueError, OSError) as exc:
        print(f"hal mcp: failed to emit alert notification: {exc}", file=sys.stderr)


async def _dispatch_tool(ctx: Context | None, mutating: bool, fn: Any, *args: Any, **kwargs: Any) -> Any:
    result = _call(fn, *args, **kwargs)
    if mutating and ALERT_SETTLE_SEC > 0:
        # Give Quickshell -> journald -> shell-debug a brief window to flush new runtime alerts.
        await asyncio.sleep(ALERT_SETTLE_SEC)
    with _alert_lock:
        alerts = health.collect_alerts(_alert_cursor)
    existing = result.get("alerts") if isinstance(result, dict) else None
    if isinstance(existing, list) and existing:
        alerts = health.merge_alerts(existing, alerts)
    if not alerts:
        return result
    await _emit_mcp_alerts(ctx, alerts)
    return {**result, "alerts": alerts} if isinstance(result, dict) else {"result": result, "alerts": alerts}


@mcp.resource("hal://state", name="Desktop State", mime_type="application/json")
def resource_state() -> str:
    """Live JSON snapshot of Quickshell and Hyprland desktop state."""
    return json.dumps(_call(health.op_state), indent=2)


@mcp.resource("hal://health", name="Desktop Health", mime_type="application/json")
def resource_health() -> str:
    """Live health diagnostic across Hyprland, Lua, Quickshell IPC, live runtime errors, monitors, and systemd."""
    return json.dumps(_call(health.op_health), indent=2)


@mcp.tool(annotations=_READ_ONLY)
async def hal_state(ctx: Context | None = None) -> Any:
    """Return a unified live JSON snapshot of Quickshell (panel, modes, audio, media, brightness, battery, net, notifs, theme, weather) and Hyprland (monitors, workspaces, active window)."""
    return await _dispatch_tool(ctx, False, health.op_state)


@mcp.tool(annotations=_READ_ONLY)
async def hal_health(ctx: Context | None = None) -> dict[str, Any]:
    """Run a one-shot health diagnostic across Hyprland config/Lua errors, monitor layout validity, Quickshell IPC, failed user systemd units, and live shell-debug QML/JS runtime errors."""
    report = _call(health.op_health)
    issues = report.get("issues") or []
    if issues and ctx is not None and ctx.request_context is not None:
        has_err = any(not str(i).startswith(("runtime warn", "deprecated:")) for i in issues)
        summary = "; ".join(str(i) for i in issues[:5])
        try:
            if has_err:
                await ctx.error(f"HAL health error(s): {summary}")
            else:
                await ctx.warning(f"HAL health warning(s): {summary}")
        except (RuntimeError, ValueError, OSError) as exc:
            print(f"hal mcp: failed to emit health notification: {exc}", file=sys.stderr)
    return report


@mcp.tool(annotations=_MUTATING)
async def hal_window(
    action: Literal["list", "active", "focus", "close", "float", "pin", "center", "swap", "fullscreen", "move", "resize"] = "list",
    target: str = "",
    value: str = "",
    extra: str = "",
    ctx: Context | None = None,
) -> Any:
    """Inspect and control Hyprland windows. Selectors accept 0x address, class substring, or title substring (empty string = active window)."""
    return await _dispatch_tool(ctx, action not in {"list", "active"}, hypr.op_window, action, target, value, extra)


@mcp.tool(annotations=_MUTATING)
async def hal_workspace(
    kind: Literal["workspace", "monitor"] = "workspace",
    action: str = "list",
    target: str = "",
    extra: str = "",
    ctx: Context | None = None,
) -> Any:
    """Inspect and control Hyprland workspaces (list, focus, step left/right, special) and monitors (kind='monitor': list, layout, dpms on/off, reload)."""
    op = hypr.op_monitor if kind == "monitor" else hypr.op_workspace
    return await _dispatch_tool(ctx, action.lower() not in {"list", "layout"}, op, action, target, extra)


@mcp.tool(annotations=_MUTATING)
async def hal_panel(
    action: Literal["status", "open", "close", "toggle", "back"] = "status",
    name: str = "",
    mode: str = "",
    ctx: Context | None = None,
) -> Any:
    """Inspect or control Quickshell panels: launcher, actions, notifications, weather, look, and power."""
    return await _dispatch_tool(ctx, action != "status", shell.op_panel, action, name, mode)


@mcp.tool(annotations=_MUTATING)
async def hal_mode(
    domain: Literal["status", "focus", "dnd", "nightlight", "awake", "battery-care", "timer", "record", "dictation", "debug"],
    action: str = "status",
    value: str = "",
    ctx: Context | None = None,
) -> Any:
    """Control desktop modes: focus/dnd, nightlight, awake, battery-care, timer, record, dictation, and debug."""
    return await _dispatch_tool(ctx, domain != "status" and action.lower() != "status", shell.op_mode, domain, action, value)


@mcp.tool(annotations=_MUTATING)
async def hal_now(
    action: Literal["status", "set", "done", "clear", "add", "next", "drop", "pull"] = "status",
    text: str = "",
    promote_next: bool = False,
    ctx: Context | None = None,
) -> Any:
    """Read or update the visible 'Now' goal anchor, Next queue, and pluggable tracker hooks."""
    return await _dispatch_tool(ctx, action != "status", now.op_now, action, text, promote_next=promote_next)


@mcp.tool(annotations=_MUTATING)
async def hal_audio(
    action: str,
    kind: Literal["audio", "brightness"] = "audio",
    target: str = "",
    value: str = "",
    ctx: Context | None = None,
) -> Any:
    """Control audio (vol/mute/mic/mic-mute/call-mute/stream-*/sink/source/media) and display brightness (kind='brightness': status|set|step)."""
    act = action.lower()
    if kind == "brightness":
        return await _dispatch_tool(ctx, act != "status", shell.op_brightness, action, value or target)
    mutating = act != "status" and not (act == "media" and target.lower() in {"", "status"})
    return await _dispatch_tool(ctx, mutating, shell.op_audio, action, target, value)


@mcp.tool(annotations=_MUTATING)
async def hal_notifications(
    action: Literal["list", "dismiss", "dismiss-app", "activate", "invoke", "clear"],
    target: str = "",
    arg: str = "",
    ctx: Context | None = None,
) -> Any:
    """Read and act on desktop notifications (list, dismiss, dismiss-app, activate, invoke, clear)."""
    return await _dispatch_tool(ctx, action != "list", shell.op_notif, action, target, arg)


def _mcp_agents(action: str, target: str, value: str) -> Any:
    if action.lower() == "set" and ":" in target:
        aid, st = target.split(":", 1)
        return agents.op_agents("set", aid, st, value)
    return agents.op_agents(action, target, value)


@mcp.tool(annotations=_MUTATING)
async def hal_system(
    subsystem: Literal["look", "net", "prefs", "clipboard", "agents", "weather", "debug", "keys", "cmd", "app", "cloud", "sys"],
    action: str = "status",
    target: str = "",
    value: str = "",
    ctx: Context | None = None,
) -> Any:
    """Control look, net, prefs, clipboard, agents, weather, debug, keys, cmd, app, cloud, and sys."""
    routes: dict[str, Any] = {
        "look": lambda: shell.op_look(action, value or target),
        "net": lambda: system.op_net(action, target, value),
        "prefs": lambda: shell.op_prefs("list" if action == "status" else action, target, value),
        "clipboard": lambda: system.op_clipboard("list" if action == "status" else action, target or value),
        "agents": lambda: _mcp_agents(action, target, value),
        "weather": lambda: shell.op_weather(action),
        "debug": lambda: health.op_debug(action),
        "keys": lambda: shell.op_keys(target or ("" if action == "status" else action)),
        "cmd": lambda: shell.op_cmd("list" if action == "status" else action, target or value),
        "app": lambda: shell.op_app("list" if action == "status" else action, target, value),
        "cloud": lambda: system.op_cloud("list" if action == "status" else action, target, value),
        "sys": lambda: system.op_sys("info" if action == "status" else action, target),
    }
    handler = routes.get(subsystem)
    if handler is None:
        raise ToolError(f"unknown subsystem: {subsystem}")
    mutating = subsystem != "keys" and action.lower() not in _SYSTEM_READ_ACTIONS
    return await _dispatch_tool(ctx, mutating, handler)


@mcp.tool(annotations=_DESTRUCTIVE)
async def hal_power(
    action: Literal["status", "cancel", "lock", "suspend", "logout", "reboot", "poweroff"] = "status",
    confirm: bool = False,
    when_done: bool = False,
    ctx: Context | None = None,
) -> dict[str, Any]:
    """Session, sleep-inhibitor status, deferred power, and power actions. Destructive actions (suspend, logout, reboot, poweroff) require confirm=true."""
    return await _dispatch_tool(ctx, action != "status", system.op_power, action, confirm=confirm, when_done=when_done)


@mcp.tool(annotations=_MUTATING)
async def hal_capture(
    kind: Literal["screen", "window", "region", "ocr"] = "screen",
    geom: str | None = None,
    monitor: str | None = None,
    window: str | None = None,
    output: str | None = None,
    lang: str | None = None,
    clipboard: bool = False,
    ctx: Context | None = None,
) -> dict[str, Any]:
    """Local-only non-blocking screenshot (screen, window, region) or OCR via grim + tesseract. Contains live private desktop state; never upload outputs publicly."""
    return await _dispatch_tool(
        ctx, True, system.op_capture, kind, geom=geom, monitor=monitor, window=window, output=output, lang=lang, to_clipboard=clipboard
    )


def create_server() -> FastMCP:
    return mcp


def run_mcp_stdio() -> None:
    reset_alert_cursor()
    mcp.run(transport="stdio", show_banner=False, log_level="WARNING")


if __name__ == "__main__":
    run_mcp_stdio()
