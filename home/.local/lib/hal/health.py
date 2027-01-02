"""Live state snapshot, one-shot health diagnostics, debug tracking, and reload."""

from __future__ import annotations

import contextlib
import json
import os
import time
from collections import OrderedDict
from collections.abc import Iterable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from hal import HalError, ipc

HEALTH_SCAN_SINCE = "15 minutes ago"
MAX_HEALTH_RUNTIME_ITEMS = 15
RELOAD_SETTLE_SEC = 0.3
QSG_VISUALIZE_MODES = ("changes", "overdraw", "batches")
_VISUALIZE_DROPIN_REL = Path("systemd/user/quickshell.service.d/90-visualize.conf")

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


def _normalize_alert(raw: dict[str, Any], *, default_severity: str = "warning") -> dict[str, Any]:
    sev_raw = str(raw.get("severity") or "").lower()
    severity = default_severity if not sev_raw else ("error" if sev_raw == "error" else "warning")
    return {
        "source": str(raw.get("source") or "unknown"),
        "severity": severity,
        "location": str(raw.get("location") or ""),
        "message": str(raw.get("message") or ""),
        "count": max(1, int(raw.get("count") or 1)),
    }


def _parse_jsonl(lines: list[str]) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    for line in lines:
        if line.strip():
            with contextlib.suppress(json.JSONDecodeError):
                if isinstance(event := json.loads(line), dict):
                    records.append(event)
    return records


def _dedup_alerts(
    records: Iterable[dict[str, Any]],
    *,
    default_severity: str = "warning",
    by_fingerprint: bool = False,
) -> list[dict[str, Any]]:
    grouped: OrderedDict[Any, dict[str, Any]] = OrderedDict()
    for raw in records:
        alert = _normalize_alert(raw, default_severity=default_severity)
        key: Any = (
            str(raw.get("fingerprint") or f"{alert['source']}:{alert['location']}:{alert['message']}")
            if by_fingerprint
            else (alert["source"], alert["location"], alert["message"])
        )
        if existing := grouped.get(key):
            existing["count"] = existing["count"] + alert["count"] if by_fingerprint else max(existing["count"], alert["count"])
            if alert["severity"] == "error":
                existing["severity"] = "error"
            if by_fingerprint:
                grouped.move_to_end(key)
        else:
            grouped[key] = alert
    return list(grouped.values())


def merge_alerts(*groups: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return _dedup_alerts(item for group in groups for item in group)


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

    def _stat(self) -> os.stat_result | None:
        try:
            return self.path.stat()
        except OSError:
            self.offset, self._ino = 0, None
            return None

    def sync_to_end(self) -> None:
        if (st := self._stat()) is not None:
            self.offset, self._ino = st.st_size, st.st_ino

    def snapshot(self) -> tuple[int, int | None]:
        return self.offset, self._ino

    def restore(self, offset: int, ino: int | None) -> None:
        self.offset = max(0, offset)
        self._ino = ino if isinstance(ino, int) else None

    def read_new(self) -> list[dict[str, Any]]:
        if (st := self._stat()) is None or (self._ino == st.st_ino and st.st_size == self.offset):
            return []
        rotated = self._ino is not None and st.st_ino != self._ino
        start = 0 if (st.st_size < self.offset or rotated) else self.offset
        try:
            with self.path.open("rb") as fh:
                fh.seek(start)
                raw = fh.read()
        except OSError:
            return []
        self._ino = st.st_ino
        if (last_nl := raw.rfind(b"\n")) < 0:
            return []
        complete = raw[: last_nl + 1]
        self.offset = start + len(complete)
        return _dedup_alerts(_parse_jsonl(complete.decode("utf-8", errors="replace").splitlines()), by_fingerprint=True)


def op_state() -> dict[str, Any]:
    def safe(fn: Any, *args: Any) -> Any:
        try:
            return fn(*args)
        except (HalError, OSError, json.JSONDecodeError) as exc:
            return {"error": str(exc)}

    with ThreadPoolExecutor(max_workers=5) as pool:
        futs = (
            pool.submit(safe, ipc.qs_hal, "state"),
            pool.submit(safe, ipc.hypr_json, "monitors"),
            pool.submit(safe, ipc.hypr_json, "workspaces"),
            pool.submit(safe, ipc.hypr_json, "activewindow"),
            pool.submit(safe, ipc.hypr_json, "clients"),
        )
        shell_state, mons, workspaces, active, clients = (f.result() for f in futs)

    mon_list = mons if isinstance(mons, list) else []
    mon_summary = [
        {
            "name": m.get("name"),
            "x": m.get("x"),
            "y": m.get("y"),
            "width": m.get("width"),
            "height": m.get("height"),
            "scale": m.get("scale"),
            "focused": bool(m.get("focused")),
            "dpms": bool(m.get("dpmsStatus")),
            "workspace": (m.get("activeWorkspace") or {}).get("name"),
        }
        for m in mon_list
    ]
    ws_summary = [
        {"id": w.get("id"), "name": w.get("name"), "monitor": w.get("monitor"), "windows": w.get("windows"), "fullscreen": bool(w.get("hasfullscreen"))}
        for w in (workspaces if isinstance(workspaces, list) else [])
    ]
    active_win = (
        {
            "address": active.get("address"),
            "class": active.get("class"),
            "title": active.get("title"),
            "workspace": (active.get("workspace") or {}).get("name"),
            "floating": bool(active.get("floating")),
            "fullscreen": active.get("fullscreen"),
        }
        if isinstance(active, dict) and active.get("address")
        else None
    )
    return {
        "shell": shell_state,
        "hyprland": {
            "activeWindow": active_win,
            "windowCount": len(clients) if isinstance(clients, list) else 0,
            "monitors": mon_summary,
            "monitorLayout": ipc.monitors_valid(mon_list) if mon_list else {"valid": True, "overlaps": [], "connected": True},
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


def _select_recent_runtime_items(items: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Keep the newest errors first so high warning volume never evicts errors from health issues."""
    errors = [item for item in items if item.get("severity") == "error"][-MAX_HEALTH_RUNTIME_ITEMS:]
    remaining = MAX_HEALTH_RUNTIME_ITEMS - len(errors)
    warnings = [item for item in items if item.get("severity") != "error"][-remaining:] if remaining > 0 else []
    return errors + warnings


def _read_daemon_errors(state_root: Path) -> tuple[dict[str, Any] | None, list[dict[str, Any]]]:
    summary = _read_json_dict(state_root / "shell-debug/summary.json")
    log_path = state_root / "shell-debug/errors.jsonl"
    try:
        lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines() if log_path.is_file() else []
    except OSError:
        lines = []
    return summary, _select_recent_runtime_items(_dedup_alerts(_parse_jsonl(lines), default_severity="error", by_fingerprint=True))


def _scan_runtime_errors(watcher_active: bool, *, log_dir: str = "") -> dict[str, Any]:
    def fail(msg: str) -> dict[str, Any]:
        return {"watcherActive": watcher_active, "source": "error", "error": f"shell-debug scan failed: {msg}", "errors": 0, "warnings": 0, "recent": []}

    argv = (
        [ipc.libexec("shell-debug"), "scan", "--log-dir", log_dir, "--json"]
        if log_dir
        else [ipc.libexec("shell-debug"), "scan", "--since", HEALTH_SCAN_SINCE, "--json"]
    )
    try:
        proc = ipc.run(argv, timeout=4.0)
        if proc.returncode != 0 or not proc.stdout.strip():
            return fail((proc.stderr or proc.stdout).decode(errors="replace").strip() or f"exit {proc.returncode}")
        scanned = json.loads(proc.stdout.decode(errors="replace"))
    except (HalError, json.JSONDecodeError, OSError) as exc:
        return fail(str(exc))

    raw_items = scanned.get("items") if isinstance(scanned, dict) else []
    normalized = [_normalize_alert(row, default_severity="error") for row in (raw_items or []) if isinstance(row, dict)]
    return {
        "watcherActive": watcher_active,
        "source": "sandbox" if log_dir else "scan",
        "since": "sandbox" if log_dir else HEALTH_SCAN_SINCE,
        "errors": sum(row["count"] for row in normalized if row["severity"] == "error"),
        "warnings": sum(row["count"] for row in normalized if row["severity"] == "warning"),
        "recent": _select_recent_runtime_items(normalized),
    }


def _watcher_active() -> bool:
    try:
        return ipc.run(["systemctl", "--user", "is-active", "--quiet", "shell-debug.service"], timeout=2.0).returncode == 0
    except HalError:
        return False


def _collect_runtime_errors() -> tuple[dict[str, Any] | None, dict[str, Any]]:
    """Collect live shell-debug errors from sandbox logs, the active daemon, or a bounded scan."""
    if sandbox_log_dir := os.environ.get("HAL_SANDBOX_LOG_DIR", "").strip():
        return None, _scan_runtime_errors(False, log_dir=sandbox_log_dir)
    active = _watcher_active()
    summary, daemon_recent = _read_daemon_errors(ipc.state_dir())
    if active and summary is not None:
        return summary, {
            "watcherActive": True,
            "source": "daemon",
            "errors": int(summary.get("errors") or 0),
            "warnings": int(summary.get("warnings") or 0),
            "recent": daemon_recent,
        }
    return summary, _scan_runtime_errors(active)


def _nonempty_lines(text: str) -> list[str]:
    return [line for line in text.splitlines() if line.strip()]


def _run_lines(argv: list[str], *, timeout: float = 4.0, include_error: bool = False, check_rc: bool = False) -> list[str]:
    try:
        proc = ipc.run(argv, timeout=timeout)
    except HalError as exc:
        return [str(exc)] if include_error else []
    return [] if check_rc and proc.returncode != 0 else _nonempty_lines(proc.stdout.decode(errors="replace"))


def _parse_lua_errors(raw: str) -> list[str]:
    return _nonempty_lines(raw.split(_LUA_CALLBACK_ERRS_MARKER, 1)[1]) if _LUA_CALLBACK_ERRS_MARKER in raw else []


def _query_hypr_errors(*, use_socket: bool, include_error: bool = False) -> tuple[list[str], list[str]]:
    if use_socket:
        return (
            _nonempty_lines(ipc.hypr_socket_query("/configerrors") or ""),
            _parse_lua_errors(ipc.hypr_socket_query(f"/eval {_LUA_CALLBACK_ERRS_CODE}") or ""),
        )
    try:
        hyprctl = ipc.find_bin("hyprctl")
    except HalError as exc:
        return ([str(exc)], [str(exc)]) if include_error else ([], [])
    cfg = _run_lines([hyprctl, "configerrors"], include_error=include_error, check_rc=not include_error)
    try:
        lua = _parse_lua_errors(ipc.run([hyprctl, "eval", _LUA_CALLBACK_ERRS_CODE], timeout=4.0).stdout.decode(errors="replace"))
    except HalError as exc:
        lua = [str(exc)] if include_error else []
    return cfg, lua


def _hypr_errors_to_alerts(cfg_errs: list[str], lua_errs: list[str]) -> list[dict[str, Any]]:
    return [
        {"source": "hyprland", "severity": "error", "location": loc, "message": err, "count": 1}
        for loc, errs in (("hyprctl:configerrors", cfg_errs), ("hyprland:lua", lua_errs))
        for err in errs
    ]


def collect_alerts(cursor: AlertCursor | None = None, *, include_hypr: bool = True) -> list[dict[str, Any]]:
    """Collect newly appended shell-debug alerts and active Hyprland config/Lua errors."""
    runtime_alerts = cursor.read_new() if cursor is not None else []
    hypr_alerts = _hypr_errors_to_alerts(*_query_hypr_errors(use_socket=True)) if include_hypr else []
    return merge_alerts(hypr_alerts, runtime_alerts)


def _check_deprecated() -> list[str]:
    try:
        lines = _run_lines([ipc.find_bin("hyprctl"), "deprecated-config"])
    except HalError:
        return []
    return [] if [ln.strip() for ln in lines] == ["all good!"] else lines


def _check_systemd_failed() -> list[str]:
    try:
        proc = ipc.run(["systemctl", "--user", "--failed", "--no-legend", "--plain"], timeout=4.0)
    except HalError as exc:
        return [str(exc)]
    return [line.split()[0] for line in proc.stdout.decode(errors="replace").splitlines() if line.strip()]


def _check_qs(timeout: float = 6.0) -> bool:
    try:
        ipc.qs_hal("panel", "status", "", "", timeout=timeout)
        return True
    except HalError:
        return False


def config_error_monitors(monitors: Any) -> list[str]:
    if not isinstance(monitors, list):
        return []
    return [
        str(m.get("name") or "unknown")
        for m in monitors
        if isinstance(m, dict)
        and isinstance(m.get("solitaryBlockedBy"), list)
        and any(str(reason).upper() == "CONFIGERROR" for reason in m["solitaryBlockedBy"])
    ]


def _check_monitors() -> tuple[dict[str, Any], list[str]]:
    try:
        monitors = ipc.hypr_json("monitors") or []
    except HalError:
        return {"valid": False, "overlaps": [], "connected": False}, []
    return ipc.monitors_valid(monitors), config_error_monitors(monitors)


def _is_emergency_super_bind(bind: dict[str, Any], *, exit_only: bool = False) -> bool:
    if int(bind.get("modmask") or 0) != _SUPER_MODMASK or bool(bind.get("has_description") or bind.get("description")):
        return False
    key = str(bind.get("key") or "").upper()
    if not exit_only:
        return key in _EMERGENCY_BIND_KEYS
    return key == "M" and str(bind.get("dispatcher") or "").strip().lower() in _EMERGENCY_EXIT_DISPATCHERS


def _detect_emergency_binds(binds: Any) -> dict[str, Any]:
    if not isinstance(binds, list):
        return {"active": False, "bindCount": 0, "reason": None, "error": "unexpected hyprctl binds payload"}
    valid = [b for b in binds if isinstance(b, dict)]
    count = len(valid)
    non_switch = [b for b in valid if not str(b.get("key") or "").startswith("switch:")]
    if not valid:
        reason = "no keybinds registered"
    elif not non_switch:
        reason = "no keyboard or mouse keybinds registered"
    elif all(_is_emergency_super_bind(b) for b in non_switch):
        reason = f"emergency-only bind table ({len(non_switch)} bind(s))"
    elif not any(b.get("has_description") or b.get("description") for b in valid) and any(
        _is_emergency_super_bind(b, exit_only=True) for b in non_switch
    ):
        reason = f"emergency exit bind active ({count} bind(s))"
    else:
        return {"active": False, "bindCount": count, "reason": None}
    return {"active": True, "bindCount": count, "reason": reason}


def _check_emergency_binds() -> dict[str, Any]:
    try:
        return _detect_emergency_binds(ipc.hypr_json("binds"))
    except HalError as exc:
        return {"active": False, "bindCount": 0, "reason": None, "error": str(exc)}


def _read_proc_info(pid_dir: Path, uid: int) -> _ProcInfo | None:
    if pid_dir.stat().st_uid != uid:
        return None
    pid = int(pid_dir.name)
    stat = ipc.read_proc_stat(pid, proc_root=pid_dir.parent)
    if stat is None or stat[1] in {"Z", "X"}:
        return None
    comm, _, ppid = stat
    argv = tuple(part.decode("utf-8", errors="replace") for part in (pid_dir / "cmdline").read_bytes().split(b"\0") if part)
    if not argv:
        return None
    cwd: str | None = None
    with contextlib.suppress(OSError):
        cwd = os.readlink(pid_dir / "cwd")
    runtime_dir: str | None = None
    with contextlib.suppress(OSError):
        for entry in (pid_dir / "environ").read_bytes().split(b"\0"):
            if entry.startswith(b"XDG_RUNTIME_DIR="):
                runtime_dir = entry[16:].decode("utf-8", errors="replace") or None
                break
    return _ProcInfo(pid=pid, ppid=ppid, comm=comm, argv=argv, cwd=cwd, runtime_dir=runtime_dir)


def _iter_user_processes(proc_root: Path = Path("/proc")) -> list[_ProcInfo]:
    uid = os.getuid()
    procs: list[_ProcInfo] = []
    try:
        entries = list(proc_root.iterdir())
    except OSError:
        return []
    for entry in entries:
        if entry.name.isdigit():
            with contextlib.suppress(OSError, ValueError):
                if (info := _read_proc_info(entry, uid)) is not None:
                    procs.append(info)
    return procs


def _consume_qs_option(args: tuple[str, ...], idx: int) -> tuple[str | None, int]:
    tok = args[idx]
    if tok in {"-p", "--path"}:
        return (args[idx + 1] if idx + 1 < len(args) else ""), idx + 2
    if tok.startswith("--path="):
        return tok.split("=", 1)[1], idx + 1
    if tok.startswith("-p") and len(tok) > 2:
        return tok[2:], idx + 1
    return None, idx + (2 if tok in _QS_VALUE_FLAGS else 1)


def _parse_qs_invocation(proc: _ProcInfo) -> tuple[bool, str | None]:
    if not proc.argv or (proc.comm not in _QS_BIN_NAMES and Path(proc.argv[0]).name not in _QS_BIN_NAMES):
        return False, None
    explicit_path: str | None = None
    args, idx = proc.argv[1:], 0
    while idx < len(args):
        tok = args[idx]
        if tok == "--":
            break
        if tok in _QS_INFO_FLAGS:
            return False, None
        if not tok.startswith("-"):
            return tok not in _QS_CLIENT_SUBCOMMANDS, explicit_path
        path_val, idx = _consume_qs_option(args, idx)
        if path_val is not None:
            explicit_path = path_val
    return True, explicit_path


def _live_shell_qml() -> Path | None:
    cfg_dir = Path(os.environ.get("XDG_CONFIG_HOME") or (Path.home() / ".config"))
    try:
        return (cfg_dir / "quickshell" / "shell.qml").resolve(strict=True)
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
        if explicit_path is not None and (issue := _validate_qs_explicit_path(proc.pid, explicit_path, proc.cwd, live_shell_qml)):
            issues.append(issue)
    if len(instances) > 1:
        pids = ", ".join(str(inst["pid"]) for inst in instances)
        issues.insert(0, f"multiple quickshell processes running ({len(instances)}): pids {pids}")
    return {"count": len(instances), "processes": instances, "issues": issues}


def _runtime_issue_lines(runtime_errs: dict[str, Any], failed_units: list[str], cfg_errs: list[str]) -> list[str]:
    failed_set = set(failed_units)
    lines = [f"runtime: {runtime_errs['error']}"] if runtime_errs.get("error") else []
    for item in runtime_errs.get("recent") or []:
        if item.get("source") == "systemd" and item.get("location") in failed_set:
            continue
        if item.get("source") == "hyprland" and item.get("location") == "hyprland.conf" and cfg_errs:
            continue
        loc = f" @ {item['location']}" if item.get("location") else ""
        cnt = f" (×{item['count']})" if item.get("count", 1) > 1 else ""
        prefix = "runtime warn" if str(item.get("severity") or "error").lower() != "error" else "runtime"
        lines.append(f"{prefix} ({item.get('source', 'shell')}{loc}): {item.get('message', '')}{cnt}")
    return lines


def _collect_health_issues(report: dict[str, Any]) -> list[str]:
    issues: list[str] = [] if report["quickshellIpc"] else ["quickshell hal IPC unavailable"]
    issues.extend(report["quickshellProcesses"]["issues"])
    issues.extend(f"configerror: {err}" for err in report["configErrors"])
    if report["monitorConfigErrors"]:
        issues.append(f"hyprland monitor CONFIGERROR active on: {', '.join(report['monitorConfigErrors'])}")
    emg = report["emergencyMode"]
    if emg.get("error"):
        issues.append(f"hyprland binds check failed: {emg['error']}")
    elif emg.get("active"):
        issues.append(f"hyprland emergency mode active: {emg['reason']}")
    issues.extend(f"lua: {err}" for err in report["luaCallbackErrors"])
    issues.extend(f"deprecated: {warn}" for warn in report["deprecatedConfig"])
    issues.extend(f"systemd failed: {unit}" for unit in report["failedUserUnits"])
    if not report["monitorLayout"].get("valid", True):
        issues.append(f"monitor layout invalid: {report['monitorLayout']}")
    issues.extend(_runtime_issue_lines(report["runtimeErrors"], report["failedUserUnits"], report["configErrors"]))
    return issues


def op_health() -> dict[str, Any]:
    with ThreadPoolExecutor(max_workers=8) as pool:
        f_hypr = pool.submit(_query_hypr_errors, use_socket=False, include_error=True)
        f_dep = pool.submit(_check_deprecated)
        f_sys = pool.submit(_check_systemd_failed)
        f_qs = pool.submit(_check_qs)
        f_qs_proc = pool.submit(lambda: _inspect_qs_processes(_iter_user_processes(), _live_shell_qml(), os.environ.get("XDG_RUNTIME_DIR")))
        f_mon = pool.submit(_check_monitors)
        f_binds = pool.submit(_check_emergency_binds)
        f_rt = pool.submit(_collect_runtime_errors)
        cfg_errs, lua_errs = f_hypr.result()
        mon_layout, mon_cfg_errs = f_mon.result()
        shell_dbg, runtime_errs = f_rt.result()
        report: dict[str, Any] = {
            "quickshellIpc": f_qs.result(),
            "quickshellProcesses": f_qs_proc.result(),
            "configErrors": cfg_errs,
            "monitorConfigErrors": mon_cfg_errs,
            "emergencyMode": f_binds.result(),
            "luaCallbackErrors": lua_errs,
            "deprecatedConfig": f_dep.result(),
            "failedUserUnits": f_sys.result(),
            "monitorLayout": mon_layout,
            "runtimeErrors": runtime_errs,
            "shellDebug": shell_dbg,
        }
    issues = _collect_health_issues(report)
    return {"healthy": not issues, "issues": issues, **report}


def _current_visualize_mode(path: Path) -> str:
    with contextlib.suppress(OSError):
        for raw in path.read_text(encoding="utf-8").splitlines():
            if (line := raw.strip()).startswith("Environment=QSG_VISUALIZE=") and (mode := line.split("=", 2)[2].strip().lower()) in QSG_VISUALIZE_MODES:
                return mode
    return "off"


def _op_debug_visualize(mode: str = "") -> dict[str, Any]:
    target, path = (mode or "status").strip().lower(), ipc.runtime_dir() / _VISUALIZE_DROPIN_REL
    if target == "status":
        cur = _current_visualize_mode(path)
        return {"action": "visualize", "mode": cur, "dropIn": str(path) if cur != "off" else None}
    if target not in (*QSG_VISUALIZE_MODES, "off"):
        raise HalError(f"unknown visualize mode: {mode} (expected {'|'.join(QSG_VISUALIZE_MODES)}|off|status)", code=2)
    if os.environ.get("HAL_SANDBOX") == "1":
        raise HalError("cannot edit host systemd drop-in inside a sandbox", code=2, tip="use 'hal sandbox start --visualize <mode>'")
    if target == "off":
        path.unlink(missing_ok=True)
        with contextlib.suppress(OSError):
            path.parent.rmdir()
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"[Service]\nEnvironment=QSG_VISUALIZE={target}\n", encoding="utf-8")
    ipc.run(["systemctl", "--user", "daemon-reload"], check=True)
    return {"action": "visualize", "mode": target, "dropIn": None if target == "off" else str(path), **op_reload("quickshell")}


def op_debug(action: str = "status", value: str = "") -> Any:
    act = action.lower()
    if act == "status":
        return {"active": _watcher_active(), "visualize": _current_visualize_mode(ipc.runtime_dir() / _VISUALIZE_DROPIN_REL), "summary": _read_json_dict(ipc.state_dir() / "shell-debug/summary.json") or {}}
    if act == "visualize":
        return _op_debug_visualize(value)
    if act in {"on", "off", "toggle", "clear"}:
        proc = ipc.run([ipc.libexec("shell-debug"), act], check=True)
        return {"action": act, "output": proc.stdout.decode(errors="replace").strip() or "ok"}
    if act in {"log", "scan"}:
        proc = ipc.run([ipc.libexec("shell-debug"), act], timeout=15.0)
        return {"action": act, "output": proc.stdout.decode(errors="replace").strip(), "exitCode": proc.returncode}
    raise HalError(f"unknown debug action: {action} (expected status|on|off|toggle|log|scan|clear|visualize)", code=2)


def _wait_hal_ipc(timeout: float = 5.0) -> bool:
    return bool(ipc.wait_until(timeout, 0.15, lambda: _check_qs(1.0)))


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
        result["ipcReady"] = _wait_hal_ipc()
        if not result["ipcReady"]:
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

    hypr_alerts = (
        _hypr_errors_to_alerts(*_query_hypr_errors(use_socket=ipc.hypr_socket_path() is not None)) if reload_hypr else []
    )
    alerts = merge_alerts(hypr_alerts, cursor.read_new(), extra_alerts)
    result["healthy"] = not has_error_alerts(alerts)
    if alerts:
        result["alerts"] = alerts
    return result
