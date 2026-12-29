"""Hyprland window, workspace, and monitor operations."""

from __future__ import annotations

from typing import Any

from hal import HalError, ipc

_FLOAT_MODES = {"on": "enable", "enable": "enable", "off": "disable", "disable": "disable", "toggle": "toggle", "": "toggle"}
_SWAP_DIRS = {"left": "left", "right": "right", "up": "up", "down": "down", "l": "left", "r": "right", "u": "up", "d": "down"}


def _find_window(selector: str) -> dict[str, Any]:
    if not selector:
        active = ipc.hypr_json("activewindow") or {}
        if not active.get("address"):
            raise HalError("no active window")
        return active
    clients = ipc.hypr_json("clients") or []
    sel = selector.removeprefix("address:").lower()
    if sel.startswith("0x"):
        for client in clients:
            if str(client.get("address") or "").lower() == sel:
                return client
    else:
        for client in clients:
            if sel in str(client.get("class") or "").lower() or sel in str(client.get("title") or "").lower():
                return client
    raise HalError(f"window not found: {selector}")


def _resolve_window_address(selector: str) -> str:
    if selector.startswith("address:"):
        return selector
    return f"address:{selector if selector.startswith('0x') else _find_window(selector)['address']}"


def _dispatch_window(
    selector: str,
    lua_template: str,
    result_key: str = "window",
    extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    addr = _resolve_window_address(selector)
    ipc.hypr_dispatch(lua_template.format(addr=ipc.lua_quote(addr)))
    return {result_key: addr, **(extra or {})}


def window_geometry(selector: str) -> tuple[str, dict[str, Any]]:
    win = _find_window(selector)
    at, size = win.get("at") or [0, 0], win.get("size") or [0, 0]
    if len(at) < 2 or len(size) < 2 or size[0] <= 0 or size[1] <= 0:
        raise HalError(f"invalid geometry for window: {win.get('class') or win.get('address')}")
    return f"{int(at[0])},{int(at[1])} {int(size[0])}x{int(size[1])}", win


def _window_list() -> list[dict[str, Any]]:
    return [
        {
            "address": c.get("address"),
            "class": c.get("class"),
            "title": c.get("title"),
            "workspace": (c.get("workspace") or {}).get("name"),
            "monitor": c.get("monitor"),
            "floating": bool(c.get("floating")),
            "pinned": bool(c.get("pinned")),
            "fullscreen": c.get("fullscreen"),
            "at": c.get("at"),
            "size": c.get("size"),
            "pid": c.get("pid"),
        }
        for c in (ipc.hypr_json("clients") or [])
        if c.get("mapped")
    ]


def _window_float(target: str, value: str, extra: str) -> dict[str, Any]:
    t_low, v_low = target.lower(), value.lower()
    if t_low in _FLOAT_MODES and value:
        mode, sel = _FLOAT_MODES[t_low], value
    elif v_low in _FLOAT_MODES and value:
        mode, sel = _FLOAT_MODES[v_low], target
    elif t_low in _FLOAT_MODES:
        mode, sel = _FLOAT_MODES[t_low], extra
    elif not value:
        mode, sel = "toggle", target
    else:
        raise HalError("float expects on|off|toggle")
    return _dispatch_window(sel, f"hl.dsp.window.float({{{{ action = {ipc.lua_quote(mode)}, window = {{addr}} }}}})", extra={"float": mode})


def _window_move(target: str, value: str) -> dict[str, Any]:
    if not target:
        raise HalError("target workspace id required")
    addr = _resolve_window_address(value)
    ws_arg = target if target.isdigit() else ipc.lua_quote(target)
    ipc.hypr_dispatch(f"hl.dsp.window.move({{ workspace = {ws_arg}, window = {ipc.lua_quote(addr)} }})")
    return {"window": addr, "workspace": target}


def _window_resize(target: str, value: str, extra: str) -> dict[str, Any]:
    if not target or not value:
        raise HalError("resize requires width and height")
    try:
        width, height = int(target), int(value)
    except ValueError as err:
        raise HalError("resize width and height must be integers", code=2) from err
    return _dispatch_window(
        extra,
        f"hl.dsp.window.resize({{{{ x = {width}, y = {height}, relative = false, window = {{addr}} }}}})",
        extra={"width": width, "height": height},
    )


def _window_focus_then(target: str, lua_cmd: str, result: dict[str, Any]) -> dict[str, Any]:
    if target:
        _dispatch_window(target, "hl.dsp.focus({{ window = {addr} }})")
    ipc.hypr_dispatch(lua_cmd)
    return result


def _window_swap(target: str) -> dict[str, Any]:
    direction = _SWAP_DIRS.get(target.lower())
    if not direction:
        raise HalError("swap expects left|right|up|down")
    ipc.hypr_dispatch(f"hl.dsp.window.swap({{ direction = {ipc.lua_quote(direction)} }})")
    return {"swapped": direction}


def _window_focus(target: str) -> dict[str, Any]:
    if not target:
        raise HalError("window selector required (address, class, or title substring)")
    return _dispatch_window(target, "hl.dsp.focus({{ window = {addr} }})", "focused")


def op_window(action: str = "list", target: str = "", value: str = "", extra: str = "") -> Any:
    handlers: dict[str, Any] = {
        "list": _window_list,
        "active": lambda: ipc.hypr_json("activewindow"),
        "focus": lambda: _window_focus(target),
        "close": lambda: _dispatch_window(target, "hl.dsp.window.close({{ window = {addr} }})", "closed"),
        "pin": lambda: _dispatch_window(target, "hl.dsp.window.pin({{ window = {addr} }})", extra={"toggled": "pin"}),
        "swap": lambda: _window_swap(target),
        "float": lambda: _window_float(target, value, extra),
        "center": lambda: _window_focus_then(target, "hl.dsp.window.center()", {"centered": True}),
        "fullscreen": lambda: _window_focus_then(target, "hl.dsp.window.fullscreen()", {"toggled": "fullscreen"}),
        "move": lambda: _window_move(target, value),
        "resize": lambda: _window_resize(target, value, extra),
    }
    if (handler := handlers.get(action.lower())) is not None:
        return handler()
    raise HalError(f"unknown window action: {action}")


def op_workspace(action: str = "list", target: str = "", extra: str = "") -> Any:
    act = action.lower()
    if act == "list":
        return ipc.hypr_json("workspaces") or []
    if act == "focus":
        if not target:
            raise HalError("workspace id or direction required")
        if target in {"left", "right", "up", "down"}:
            ipc.hypr_dispatch(f'function() require("hyprland.workspaces").focus({ipc.lua_quote(target)}) end')
        else:
            ws = int(target) if target.isdigit() else ipc.lua_quote(target)
            ipc.hypr_dispatch(f"hl.dsp.focus({{ workspace = {ws} }})")
        return {"focused": target}
    if act == "step":
        if target not in {"left", "right"}:
            raise HalError("step expects left or right")
        mon_arg = f", {ipc.lua_quote(extra)}" if extra else ""
        ipc.hypr_dispatch(f'function() require("hyprland.workspaces").step({ipc.lua_quote(target)}{mon_arg}) end')
        return {"stepped": target, "monitor": extra or None}
    if act == "special":
        return ipc.qs_hal("special", target or "list", extra, "")
    raise HalError(f"unknown workspace action: {action}")


def _resolve_monitor(target: str) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    if not target:
        raise HalError("monitor name required")
    mons = [m for m in (ipc.hypr_json("monitors all") or []) if m.get("name") != "FALLBACK"]
    needle = target.lower()
    for mon in mons:
        name, desc = str(mon.get("name") or ""), str(mon.get("description") or "")
        if needle in {name.lower(), desc.lower(), f"desc:{desc}".lower()}:
            return mon, mons
    raise HalError(f"monitor not found: {target}")


def _monitor_output(mon: dict[str, Any]) -> str:
    desc = str(mon.get("description") or "")
    return f"desc:{desc}" if desc else str(mon.get("name") or "")


def op_monitor(action: str = "list", target: str = "", extra: str = "") -> Any:
    act = action.lower()
    if act in {"list", "layout"}:
        mons = ipc.hypr_json("monitors") or []
        return {"monitors": mons, "layout": ipc.monitors_valid(mons)}
    if act == "dpms":
        if target not in {"on", "off"}:
            raise HalError("dpms expects on or off")
        mon_part = f", monitor = {ipc.lua_quote(extra)}" if extra else ""
        ipc.hypr_dispatch(f"hl.dsp.dpms({{ action = {ipc.lua_quote(target)}{mon_part} }})")
        return {"dpms": target, "monitor": extra or "all"}
    if act in {"disable", "enable"}:
        mon, mons = _resolve_monitor(target)
        out = _monitor_output(mon)
        if act == "disable":
            active = [m for m in mons if not m.get("disabled") and m.get("x", 0) > -10000]
            if not mon.get("disabled") and len(active) <= 1:
                raise HalError("cannot disable the only active display")
            ipc.hypr_dispatch(f"function() hl.monitor({{ output = {ipc.lua_quote(out)}, disabled = true }}) end")
            return {"monitor": mon.get("name"), "disabled": True}
        w, h, hz = mon.get("width") or 0, mon.get("height") or 0, mon.get("refreshRate") or 0
        mode = f"{w}x{h}@{hz:.2f}" if w > 0 and h > 0 and hz > 0 else "preferred"
        ipc.hypr_dispatch(
            f"function() hl.monitor({{ output = {ipc.lua_quote(out)}, mode = {ipc.lua_quote(mode)}, "
            f'position = "auto", scale = {mon.get("scale") or 1}, disabled = false }}) end'
        )
        return {"monitor": mon.get("name"), "disabled": False}
    if act == "reload":
        ipc.run([ipc.find_bin("hyprctl"), "reload"], check=True)
        return {"reloaded": True}
    raise HalError(f"unknown monitor action: {action}")
