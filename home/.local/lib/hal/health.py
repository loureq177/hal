"""Live state snapshot, one-shot health diagnostics, debug tracking, reload, and events."""

from __future__ import annotations

import json
import os
import socket
import time
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any

from hal import HalError, ipc

HEALTH_SCAN_SINCE = "15 minutes ago"
MAX_HEALTH_RUNTIME_ITEMS = 15
RELOAD_SETTLE_SEC = 0.3

_LUA_CALLBACK_ERRS_MARKER = "HAL_LUA_ERRS:"
_LUA_CALLBACK_ERRS_CODE = (
    'local out = {}; local e = debug and debug.getregistry and debug.getregistry()["hl_lua_callback_errors"]; '
    'if type(e) == "table" then for _, m in pairs(e) do for msg in pairs(m) do table.insert(out, tostring(msg)) end end end; '
    f'error("{_LUA_CALLBACK_ERRS_MARKER}" .. table.concat(out, "\\n"))'
)

_SUPER_MODMASK = 64
_EMERGENCY_BIND_KEYS = frozenset({"Q", "R", "M"})
_EMERGENCY_EXIT_DISPATCHERS = frozenset({"exit", "hl.dispatcher(exit)"})
_QS_BIN_NAMES = frozenset({"quickshell", "qs"})
_QS_CLIENT_SUBCOMMANDS = frozenset({"ipc", "list", "log", "kill", "msg"})
_QS_INFO_FLAGS = frozenset({"-h", "--help", "-V", "--version"})
_QS_VALUE_FLAGS = frozenset({"-p", "--path", "-c", "--config", "-m", "--manifest", "--log-rules", "--debug"})


@dataclass(frozen=True)
class _ProcInfo:
    pid: int
    ppid: int
    comm: str
    argv: tuple[str, ...]
    cwd: str | None = None
    runtime_dir: str | None = None


def _normalize_severity(raw: Any) -> str:
    return "error" if str(raw or "").lower() == "error" else "warning"


def _group_alert_lines(lines: list[str]) -> list[dict[str, Any]]:
    grouped: OrderedDict[str, dict[str, Any]] = OrderedDict()
    for line in lines:
        if not line.strip():
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(event, dict):
            continue
        source = str(event.get("source") or "unknown")
        location = str(event.get("location") or "")
        message = str(event.get("message") or "")
        severity = _normalize_severity(event.get("severity"))
        fp = str(event.get("fingerprint") or f"{source}:{location}:{message}")
        if fp in grouped:
            grouped[fp]["count"] += 1
            if severity == "error":
                grouped[fp]["severity"] = "error"
            grouped.move_to_end(fp)
        else:
            grouped[fp] = {
                "source": source,
                "severity": severity,
                "location": location,
                "message": message,
                "count": 1,
            }
    return list(grouped.values())


def merge_alerts(*groups: list[dict[str, Any]]) -> list[dict[str, Any]]:
    merged: OrderedDict[tuple[str, str, str], dict[str, Any]] = OrderedDict()
    for group in groups:
        for alert in group:
            key = (
                str(alert.get("source") or "unknown"),
                str(alert.get("location") or ""),
                str(alert.get("message") or ""),
            )
            severity = _normalize_severity(alert.get("severity"))
            count = max(1, int(alert.get("count") or 1))
            if key in merged:
                if severity == "error":
                    merged[key]["severity"] = "error"
                merged[key]["count"] = max(merged[key]["count"], count)
            else:
                merged[key] = {
                    "source": key[0],
                    "severity": severity,
                    "location": key[1],
                    "message": key[2],
                    "count": count,
                }
    return list(merged.values())


def has_error_alerts(alerts: list[dict[str, Any]]) -> bool:
    return any(alert.get("severity") == "error" for alert in alerts)


class AlertCursor:
    """Tracks byte offset and inode of shell-debug's errors.jsonl for O(new bytes) delta reads."""

    def __init__(self, log_path: Path | None = None, *, from_end: bool = True) -> None:
        self._log_path = log_path
        self.offset = 0
        self._ino: int | None = None
        if from_end:
            self.sync_to_end()

    @property
    def path(self) -> Path:
        return self._log_path if self._log_path is not None else ipc.state_dir() / "shell-debug/errors.jsonl"

    def sync_to_end(self) -> None:
        try:
            st = self.path.stat()
        except OSError:
            self.offset = 0
            self._ino = None
            return
        self.offset = st.st_size
        self._ino = st.st_ino

    def read_new(self) -> list[dict[str, Any]]:
        path = self.path
        try:
            st = path.stat()
        except OSError:
            self.offset = 0
            self._ino = None
            return []
        if self._ino == st.st_ino and st.st_size == self.offset:
            return []
        rotated = self._ino is not None and st.st_ino != self._ino
        start = 0 if (st.st_size < self.offset or rotated) else self.offset
        try:
            with path.open("rb") as fh:
                fh.seek(start)
                raw = fh.read()
        except OSError:
            return []
        last_nl = raw.rfind(b"\n")
        if last_nl < 0:
            self._ino = st.st_ino
            return []
        complete = raw[: last_nl + 1]
        self.offset = start + len(complete)
        self._ino = st.st_ino
        return _group_alert_lines(complete.decode("utf-8", errors="replace").splitlines())


def _summarize_monitors(monitors: Any) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    if not isinstance(monitors, list):
        return [], {"valid": True, "overlaps": [], "connected": True}
    summary = [
        {
            "name": mon.get("name"),
            "x": mon.get("x"),
            "y": mon.get("y"),
            "width": mon.get("width"),
            "height": mon.get("height"),
            "scale": mon.get("scale"),
            "focused": bool(mon.get("focused")),
            "dpms": bool(mon.get("dpmsStatus")),
            "workspace": (mon.get("activeWorkspace") or {}).get("name"),
        }
        for mon in monitors
    ]
    return summary, ipc.monitors_valid(monitors)


def _summarize_workspaces(workspaces: Any) -> list[dict[str, Any]]:
    if not isinstance(workspaces, list):
        return []
    return [
        {
            "id": ws.get("id"),
            "name": ws.get("name"),
            "monitor": ws.get("monitor"),
            "windows": ws.get("windows"),
            "fullscreen": bool(ws.get("hasfullscreen")),
        }
        for ws in workspaces
    ]


def _summarize_active_window(active: Any) -> dict[str, Any] | None:
    if not isinstance(active, dict) or not active.get("address"):
        return None
    return {
        "address": active.get("address"),
        "class": active.get("class"),
        "title": active.get("title"),
        "workspace": (active.get("workspace") or {}).get("name"),
        "floating": bool(active.get("floating")),
        "fullscreen": active.get("fullscreen"),
    }


def op_state() -> dict[str, Any]:
    def safe(fn: Any, *args: Any) -> Any:
        try:
            return fn(*args)
        except (HalError, OSError, json.JSONDecodeError) as exc:
            return {"error": str(exc)}

    with ThreadPoolExecutor(max_workers=5) as pool:
        f_shell = pool.submit(safe, ipc.qs_hal, "state")
        f_mons = pool.submit(safe, ipc.hypr_json, "monitors")
        f_ws = pool.submit(safe, ipc.hypr_json, "workspaces")
        f_win = pool.submit(safe, ipc.hypr_json, "activewindow")
        f_clients = pool.submit(safe, ipc.hypr_json, "clients")
        shell_state = f_shell.result()
        mon_summary, layout_info = _summarize_monitors(f_mons.result())
        ws_summary = _summarize_workspaces(f_ws.result())
        active_win = _summarize_active_window(f_win.result())
        clients = f_clients.result()

    return {
        "shell": shell_state,
        "hyprland": {
            "activeWindow": active_win,
            "windowCount": len(clients) if isinstance(clients, list) else 0,
            "monitors": mon_summary,
            "monitorLayout": layout_info,
            "workspaces": ws_summary,
        },
    }


def _read_json_dict(path: Path) -> dict[str, Any] | None:
    if not path.is_file():
        return None
    try:
        parsed = json.loads(path.read_text(encoding="utf-8"))
        return parsed if isinstance(parsed, dict) else None
    except (OSError, json.JSONDecodeError):
        return None


def _read_jsonl_records(path: Path) -> list[dict[str, Any]]:
    if not path.is_file():
        return []
    records: list[dict[str, Any]] = []
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return []
    for line in lines:
        if not line.strip():
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(event, dict):
            records.append(event)
    return records


def _select_recent_runtime_items(items: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Keep the newest errors first so high warning volume never evicts errors from health issues."""
    errors = [item for item in items if item.get("severity") == "error"]
    warnings = [item for item in items if item.get("severity") != "error"]
    kept_errors = errors[-MAX_HEALTH_RUNTIME_ITEMS:]
    remaining = MAX_HEALTH_RUNTIME_ITEMS - len(kept_errors)
    kept_warnings = warnings[-remaining:] if remaining > 0 else []
    return kept_errors + kept_warnings


def _read_daemon_errors(state_root: Path) -> tuple[dict[str, Any] | None, list[dict[str, Any]]]:
    summary = _read_json_dict(state_root / "shell-debug/summary.json")
    grouped: OrderedDict[str, dict[str, Any]] = OrderedDict()
    for event in _read_jsonl_records(state_root / "shell-debug/errors.jsonl"):
        fp = str(event.get("fingerprint") or f"{event.get('source')}:{event.get('location')}:{event.get('message')}")
        if fp in grouped:
            grouped[fp]["count"] += 1
            grouped.move_to_end(fp)
        else:
            grouped[fp] = {
                "severity": str(event.get("severity") or "error"),
                "source": str(event.get("source") or "unknown"),
                "location": str(event.get("location") or ""),
                "message": str(event.get("message") or ""),
                "count": 1,
            }
    return summary, _select_recent_runtime_items(list(grouped.values()))


def _scan_runtime_errors(watcher_active: bool) -> dict[str, Any]:
    try:
        proc = ipc.run([ipc.libexec("shell-debug"), "scan", "--since", HEALTH_SCAN_SINCE, "--json"], timeout=4.0)
        if proc.returncode != 0 or not proc.stdout.strip():
            detail = (proc.stderr or proc.stdout).decode(errors="replace").strip() or f"exit {proc.returncode}"
            return {"watcherActive": watcher_active, "source": "error", "error": f"shell-debug scan failed: {detail}", "errors": 0, "warnings": 0, "recent": []}
        scanned = json.loads(proc.stdout.decode(errors="replace"))
    except (HalError, json.JSONDecodeError, OSError) as exc:
        return {"watcherActive": watcher_active, "source": "error", "error": f"shell-debug scan failed: {exc}", "errors": 0, "warnings": 0, "recent": []}

    raw_items = scanned.get("items") if isinstance(scanned, dict) else []
    normalized = [
        {
            "severity": str(row.get("severity") or "error"),
            "source": str(row.get("source") or "unknown"),
            "location": str(row.get("location") or ""),
            "message": str(row.get("message") or ""),
            "count": int(row.get("count") or 1),
        }
        for row in (raw_items or [])
        if isinstance(row, dict)
    ]
    return {
        "watcherActive": watcher_active,
        "source": "scan",
        "since": HEALTH_SCAN_SINCE,
        "errors": sum(row["count"] for row in normalized if row["severity"] == "error"),
        "warnings": sum(row["count"] for row in normalized if row["severity"] == "warning"),
        "recent": _select_recent_runtime_items(normalized),
    }


def _collect_runtime_errors() -> tuple[dict[str, Any] | None, dict[str, Any]]:
    """Collect live shell-debug errors from the active daemon or a bounded one-shot scan."""
    state_root = ipc.state_dir()
    try:
        watcher_active = (
            ipc.run(["systemctl", "--user", "is-active", "--quiet", "shell-debug.service"], timeout=2.0).returncode == 0
        )
    except HalError:
        watcher_active = False

    summary, daemon_recent = _read_daemon_errors(state_root)
    if watcher_active and summary is not None:
        return summary, {
            "watcherActive": True,
            "source": "daemon",
            "errors": int(summary.get("errors") or 0),
            "warnings": int(summary.get("warnings") or 0),
            "recent": daemon_recent,
        }
    return summary, _scan_runtime_errors(watcher_active)


def _parse_lua_errors(raw: str) -> list[str]:
    if _LUA_CALLBACK_ERRS_MARKER not in raw:
        return []
    return [line for line in raw.split(_LUA_CALLBACK_ERRS_MARKER, 1)[1].strip().splitlines() if line.strip()]


def _hypr_errors_to_alerts(cfg_errs: list[str], lua_errs: list[str]) -> list[dict[str, Any]]:
    alerts = [
        {"source": "hyprland", "severity": "error", "location": "hyprctl:configerrors", "message": err, "count": 1}
        for err in cfg_errs
    ]
    alerts.extend(
        {"source": "hyprland", "severity": "error", "location": "hyprland:lua", "message": err, "count": 1}
        for err in lua_errs
    )
    return alerts


def _active_hypr_alerts() -> list[dict[str, Any]]:
    raw_cfg = ipc.hypr_socket_query("/configerrors")
    raw_lua = ipc.hypr_socket_query(f"/eval {_LUA_CALLBACK_ERRS_CODE}")
    cfg_errs = [line for line in (raw_cfg or "").splitlines() if line.strip()]
    lua_errs = _parse_lua_errors(raw_lua or "")
    return _hypr_errors_to_alerts(cfg_errs, lua_errs)


def collect_alerts(
    cursor: AlertCursor | None = None,
    *,
    include_hypr: bool = True,
) -> list[dict[str, Any]]:
    """Collect newly appended shell-debug alerts and active Hyprland config/Lua errors."""
    runtime_alerts = cursor.read_new() if cursor is not None else []
    hypr_alerts = _active_hypr_alerts() if include_hypr else []
    return merge_alerts(hypr_alerts, runtime_alerts)


def _check_configerrors() -> list[str]:
    try:
        proc = ipc.run([ipc.find_bin("hyprctl"), "configerrors"], timeout=4.0)
    except HalError as exc:
        return [str(exc)]
    return [line for line in proc.stdout.decode(errors="replace").splitlines() if line.strip()]


def _check_lua_errors() -> list[str]:
    try:
        proc = ipc.run([ipc.find_bin("hyprctl"), "eval", _LUA_CALLBACK_ERRS_CODE], timeout=4.0)
    except HalError as exc:
        return [str(exc)]
    return _parse_lua_errors(proc.stdout.decode(errors="replace"))


def _check_deprecated() -> list[str]:
    try:
        proc = ipc.run([ipc.find_bin("hyprctl"), "deprecated-config"], timeout=4.0)
    except HalError:
        return []
    txt = proc.stdout.decode(errors="replace").strip()
    if not txt or txt == "all good!":
        return []
    return [line for line in txt.splitlines() if line.strip()]


def _check_systemd_failed() -> list[str]:
    try:
        proc = ipc.run(["systemctl", "--user", "--failed", "--no-legend", "--plain"], timeout=4.0)
    except HalError as exc:
        return [str(exc)]
    return [line.split()[0] for line in proc.stdout.decode(errors="replace").splitlines() if line.strip()]


def _check_qs() -> bool:
    try:
        ipc.qs_hal("panel", "status", "", "")
        return True
    except HalError:
        return False


def _config_error_monitors(monitors: Any) -> list[str]:
    if not isinstance(monitors, list):
        return []
    flagged: list[str] = []
    for mon in monitors:
        if not isinstance(mon, dict):
            continue
        blocked = mon.get("solitaryBlockedBy")
        if isinstance(blocked, list) and any(str(reason).upper() == "CONFIGERROR" for reason in blocked):
            flagged.append(str(mon.get("name") or "unknown"))
    return flagged


def _check_monitors() -> tuple[dict[str, Any], list[str]]:
    try:
        monitors = ipc.hypr_json("monitors") or []
    except HalError:
        return {"valid": False, "overlaps": [], "connected": False}, []
    return ipc.monitors_valid(monitors), _config_error_monitors(monitors)


def _bind_has_description(bind: dict[str, Any]) -> bool:
    return bool(bind.get("has_description") or bind.get("description"))


def _is_emergency_super_bind(bind: dict[str, Any]) -> bool:
    return (
        int(bind.get("modmask") or 0) == _SUPER_MODMASK
        and str(bind.get("key") or "").upper() in _EMERGENCY_BIND_KEYS
        and not _bind_has_description(bind)
    )


def _is_emergency_exit_bind(bind: dict[str, Any]) -> bool:
    dispatcher = str(bind.get("dispatcher") or "").strip().lower()
    return (
        int(bind.get("modmask") or 0) == _SUPER_MODMASK
        and str(bind.get("key") or "").upper() == "M"
        and not _bind_has_description(bind)
        and dispatcher in _EMERGENCY_EXIT_DISPATCHERS
    )


def _detect_emergency_binds(binds: Any) -> dict[str, Any]:
    if not isinstance(binds, list):
        return {"active": False, "bindCount": 0, "reason": None, "error": "unexpected hyprctl binds payload"}
    valid = [bind for bind in binds if isinstance(bind, dict)]
    count = len(valid)
    if count == 0:
        return {"active": True, "bindCount": 0, "reason": "no keybinds registered"}
    non_switch = [bind for bind in valid if not str(bind.get("key") or "").startswith("switch:")]
    if not non_switch:
        return {"active": True, "bindCount": count, "reason": "no keyboard or mouse keybinds registered"}
    if all(_is_emergency_super_bind(bind) for bind in non_switch):
        return {"active": True, "bindCount": count, "reason": f"emergency-only bind table ({len(non_switch)} bind(s))"}
    described = sum(1 for bind in valid if _bind_has_description(bind))
    if described == 0 and any(_is_emergency_exit_bind(bind) for bind in non_switch):
        return {"active": True, "bindCount": count, "reason": f"emergency exit bind active ({count} bind(s))"}
    return {"active": False, "bindCount": count, "reason": None}


def _check_emergency_binds() -> dict[str, Any]:
    try:
        return _detect_emergency_binds(ipc.hypr_json("binds"))
    except HalError as exc:
        return {"active": False, "bindCount": 0, "reason": None, "error": str(exc)}


def _read_proc_info(pid_dir: Path, uid: int) -> _ProcInfo | None:
    if pid_dir.stat().st_uid != uid:
        return None
    stat_text = (pid_dir / "stat").read_text(encoding="utf-8", errors="replace")
    lparen = stat_text.find("(")
    rparen = stat_text.rfind(")")
    if lparen < 0 or rparen <= lparen:
        return None
    comm = stat_text[lparen + 1 : rparen]
    rest = stat_text[rparen + 2 :].split()
    if len(rest) < 2 or rest[0] in {"Z", "X"}:
        return None
    raw_cmd = (pid_dir / "cmdline").read_bytes()
    argv = tuple(part.decode("utf-8", errors="replace") for part in raw_cmd.split(b"\0") if part)
    if not argv:
        return None
    try:
        cwd = os.readlink(pid_dir / "cwd")
    except OSError:
        cwd = None
    runtime_dir: str | None = None
    try:
        for entry in (pid_dir / "environ").read_bytes().split(b"\0"):
            if entry.startswith(b"XDG_RUNTIME_DIR="):
                runtime_dir = entry[16:].decode("utf-8", errors="replace") or None
                break
    except OSError:
        pass
    return _ProcInfo(pid=int(pid_dir.name), ppid=int(rest[1]), comm=comm, argv=argv, cwd=cwd, runtime_dir=runtime_dir)


def _iter_user_processes(proc_root: Path = Path("/proc")) -> list[_ProcInfo]:
    uid = os.getuid()
    procs: list[_ProcInfo] = []
    try:
        entries = list(proc_root.iterdir())
    except OSError:
        return []
    for entry in entries:
        if not entry.name.isdigit():
            continue
        try:
            info = _read_proc_info(entry, uid)
        except (OSError, ValueError):
            continue
        if info is not None:
            procs.append(info)
    return procs


def _consume_qs_option(args: tuple[str, ...], idx: int) -> tuple[str | None, int]:
    token = args[idx]
    if token in {"-p", "--path"}:
        val = args[idx + 1] if idx + 1 < len(args) else ""
        return val, idx + 2
    if token.startswith("--path="):
        return token.split("=", 1)[1], idx + 1
    if token.startswith("-p") and len(token) > 2:
        return token[2:], idx + 1
    if token in _QS_VALUE_FLAGS:
        return None, idx + 2
    return None, idx + 1


def _parse_qs_invocation(proc: _ProcInfo) -> tuple[bool, str | None]:
    if not proc.argv:
        return False, None
    if proc.comm not in _QS_BIN_NAMES and Path(proc.argv[0]).name not in _QS_BIN_NAMES:
        return False, None
    explicit_path: str | None = None
    args = proc.argv[1:]
    idx = 0
    while idx < len(args):
        token = args[idx]
        if token == "--":
            break
        if token in _QS_INFO_FLAGS:
            return False, None
        if not token.startswith("-"):
            return token not in _QS_CLIENT_SUBCOMMANDS, explicit_path
        path_val, idx = _consume_qs_option(args, idx)
        if path_val is not None:
            explicit_path = path_val
    return True, explicit_path


def _live_shell_qml() -> Path | None:
    cfg_dir = Path(os.environ.get("XDG_CONFIG_HOME") or (Path.home() / ".config"))
    entry = cfg_dir / "quickshell" / "shell.qml"
    try:
        return entry.resolve(strict=True)
    except OSError:
        return None


def _validate_qs_explicit_path(pid: int, explicit_path: str, cwd: str | None, live_shell_qml: Path | None) -> str | None:
    target = Path(explicit_path)
    if not target.is_absolute() and cwd:
        target = Path(cwd) / target
    entry = target / "shell.qml" if target.is_dir() else target
    try:
        resolved = entry.resolve(strict=True)
    except OSError:
        return f"quickshell pid {pid} points to deleted or missing path: {explicit_path}"
    if live_shell_qml is None:
        return f"quickshell pid {pid} runs -p {explicit_path} while live ~/.config/quickshell/shell.qml is missing"
    if resolved != live_shell_qml:
        return f"quickshell pid {pid} runs non-live checkout {resolved} (live: {live_shell_qml})"
    return None


def _inspect_qs_processes(
    procs: list[_ProcInfo],
    live_shell_qml: Path | None,
    current_runtime_dir: str | None = None,
) -> dict[str, Any]:
    instances: list[dict[str, Any]] = []
    issues: list[str] = []
    for proc in sorted(procs, key=lambda p: p.pid):
        if current_runtime_dir and proc.runtime_dir and proc.runtime_dir != current_runtime_dir:
            continue
        is_shell, explicit_path = _parse_qs_invocation(proc)
        if not is_shell:
            continue
        instances.append({"pid": proc.pid, "ppid": proc.ppid, "comm": proc.comm, "path": explicit_path})
        if explicit_path is not None:
            path_issue = _validate_qs_explicit_path(proc.pid, explicit_path, proc.cwd, live_shell_qml)
            if path_issue:
                issues.append(path_issue)
    if len(instances) > 1:
        pids = ", ".join(str(inst["pid"]) for inst in instances)
        issues.insert(0, f"multiple quickshell processes running ({len(instances)}): pids {pids}")
    return {"count": len(instances), "processes": instances, "issues": issues}


def _check_qs_processes() -> dict[str, Any]:
    return _inspect_qs_processes(_iter_user_processes(), _live_shell_qml(), os.environ.get("XDG_RUNTIME_DIR"))


def _runtime_issue_lines(runtime_errs: dict[str, Any], failed_units: list[str], cfg_errs: list[str]) -> list[str]:
    failed_set = set(failed_units)
    lines: list[str] = []
    if runtime_errs.get("error"):
        lines.append(f"runtime: {runtime_errs['error']}")
    for item in runtime_errs.get("recent") or []:
        sev = str(item.get("severity") or "error").lower()
        if item.get("source") == "systemd" and item.get("location") in failed_set:
            continue
        if item.get("source") == "hyprland" and item.get("location") == "hyprland.conf" and cfg_errs:
            continue
        loc = f" @ {item['location']}" if item.get("location") else ""
        cnt = f" (×{item['count']})" if item.get("count", 1) > 1 else ""
        prefix = "runtime warn" if sev != "error" else "runtime"
        lines.append(f"{prefix} ({item.get('source', 'shell')}{loc}): {item.get('message', '')}{cnt}")
    return lines


def op_health() -> dict[str, Any]:
    with ThreadPoolExecutor(max_workers=9) as pool:
        f_cfg = pool.submit(_check_configerrors)
        f_lua = pool.submit(_check_lua_errors)
        f_dep = pool.submit(_check_deprecated)
        f_sys = pool.submit(_check_systemd_failed)
        f_qs = pool.submit(_check_qs)
        f_qs_proc = pool.submit(_check_qs_processes)
        f_mon = pool.submit(_check_monitors)
        f_binds = pool.submit(_check_emergency_binds)
        f_rt = pool.submit(_collect_runtime_errors)
        cfg_errs = f_cfg.result()
        lua_errs = f_lua.result()
        dep_warns = f_dep.result()
        failed_units = f_sys.result()
        qs_alive = f_qs.result()
        qs_procs = f_qs_proc.result()
        mon_layout, mon_cfg_errs = f_mon.result()
        emergency_mode = f_binds.result()
        shell_dbg, runtime_errs = f_rt.result()

    issues: list[str] = []
    if not qs_alive:
        issues.append("quickshell hal IPC unavailable")
    issues.extend(qs_procs["issues"])
    issues.extend(f"configerror: {err}" for err in cfg_errs)
    if mon_cfg_errs:
        issues.append(f"hyprland monitor CONFIGERROR active on: {', '.join(mon_cfg_errs)}")
    if emergency_mode.get("error"):
        issues.append(f"hyprland binds check failed: {emergency_mode['error']}")
    elif emergency_mode.get("active"):
        issues.append(f"hyprland emergency mode active: {emergency_mode['reason']}")
    issues.extend(f"lua: {err}" for err in lua_errs)
    issues.extend(f"deprecated: {warn}" for warn in dep_warns)
    issues.extend(f"systemd failed: {unit}" for unit in failed_units)
    if not mon_layout.get("valid", True):
        issues.append(f"monitor layout invalid: {mon_layout}")
    issues.extend(_runtime_issue_lines(runtime_errs, failed_units, cfg_errs))

    return {
        "healthy": len(issues) == 0,
        "issues": issues,
        "quickshellIpc": qs_alive,
        "quickshellProcesses": qs_procs,
        "configErrors": cfg_errs,
        "monitorConfigErrors": mon_cfg_errs,
        "emergencyMode": emergency_mode,
        "luaCallbackErrors": lua_errs,
        "deprecatedConfig": dep_warns,
        "failedUserUnits": failed_units,
        "monitorLayout": mon_layout,
        "runtimeErrors": runtime_errs,
        "shellDebug": shell_dbg,
    }


def op_debug(action: str = "status") -> Any:
    act = action.lower()
    if act == "status":
        summary = _read_json_dict(ipc.state_dir() / "shell-debug/summary.json") or {}
        is_on = ipc.run(["systemctl", "--user", "is-active", "--quiet", "shell-debug.service"]).returncode == 0
        return {"active": is_on, "summary": summary}
    if act in {"on", "off", "toggle", "clear"}:
        proc = ipc.run([ipc.libexec("shell-debug"), act], check=True)
        return {"action": act, "output": proc.stdout.decode(errors="replace").strip() or "ok"}
    if act in {"log", "scan"}:
        proc = ipc.run([ipc.libexec("shell-debug"), act], timeout=15.0)
        return {"action": act, "output": proc.stdout.decode(errors="replace").strip(), "exitCode": proc.returncode}
    raise HalError(f"unknown debug action: {action} (expected status|on|off|toggle|log|scan|clear)")


def _wait_hal_ipc(timeout: float = 5.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            ipc.qs_hal("panel", "status", "", "", timeout=1.0)
            return True
        except HalError:
            time.sleep(0.15)
    return False


def _reload_hypr_alerts(check_hypr: bool) -> list[dict[str, Any]]:
    if not check_hypr:
        return []
    if ipc.hypr_socket_path() is not None:
        return _active_hypr_alerts()
    cfg_errs: list[str] = []
    try:
        proc = ipc.run([ipc.find_bin("hyprctl"), "configerrors"], timeout=4.0)
        if proc.returncode == 0:
            cfg_errs = [line for line in proc.stdout.decode(errors="replace").splitlines() if line.strip()]
    except HalError:
        pass
    lua_errs: list[str] = []
    try:
        proc = ipc.run([ipc.find_bin("hyprctl"), "eval", _LUA_CALLBACK_ERRS_CODE], timeout=4.0)
        lua_errs = _parse_lua_errors(proc.stdout.decode(errors="replace"))
    except HalError:
        pass
    return _hypr_errors_to_alerts(cfg_errs, lua_errs)


def op_reload(target: str = "quickshell", *, settle_sec: float = RELOAD_SETTLE_SEC) -> dict[str, Any]:
    what = (target or "quickshell").lower()
    if what not in {"hypr", "hyprland", "qs", "quickshell", "shell", "hal", "all"}:
        raise HalError(f"unknown reload target: {what} (expected quickshell|hyprland|all)")

    reload_hypr = what in {"hypr", "hyprland", "all"}
    reload_qs = what in {"qs", "quickshell", "shell", "hal", "all"}
    cursor = AlertCursor(from_end=True)

    reloaded: list[str] = []
    if reload_hypr:
        ipc.run([ipc.find_bin("hyprctl"), "reload"], check=True)
        reloaded.append("hyprland")

    result: dict[str, Any] = {"reloaded": reloaded}
    extra_alerts: list[dict[str, Any]] = []
    if reload_qs:
        ipc.run(["systemctl", "--user", "reset-failed", "quickshell.service"], check=False)
        ipc.run(["systemctl", "--user", "restart", "quickshell.service"], check=True)
        reloaded.append("quickshell")
        ipc_ready = _wait_hal_ipc()
        result["ipcReady"] = ipc_ready
        if not ipc_ready:
            extra_alerts.append(
                {
                    "source": "quickshell",
                    "severity": "error",
                    "location": "quickshell:ipc",
                    "message": "quickshell hal IPC unavailable after reload",
                    "count": 1,
                }
            )

    if settle_sec > 0:
        time.sleep(settle_sec)

    alerts = merge_alerts(_reload_hypr_alerts(reload_hypr), cursor.read_new(), extra_alerts)
    result["healthy"] = not has_error_alerts(alerts)
    if alerts:
        result["alerts"] = alerts
    return result


def op_events(count: int = 0) -> None:
    sig = os.environ.get("HYPRLAND_INSTANCE_SIGNATURE")
    if not sig:
        raise HalError("HYPRLAND_INSTANCE_SIGNATURE not set")
    sock_path = ipc.runtime_dir() / "hypr" / sig / ".socket2.sock"
    if not sock_path.exists():
        raise HalError(f"Hyprland event socket not found: {sock_path}")
    emitted = 0
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.connect(str(sock_path))
        stream = sock.makefile("r", encoding="utf-8", errors="replace")
        for line in stream:
            line = line.rstrip("\n")
            ev, _, data = line.partition(">>")
            rec = {"ts": datetime.now().isoformat(timespec="milliseconds"), "event": ev, "data": data}
            print(json.dumps(rec), flush=True)
            emitted += 1
            if count > 0 and emitted >= count:
                break
