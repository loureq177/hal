"""Antigravity / T3 Code lifecycle hooks for zero-spam live desktop error feedback."""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import sys
from pathlib import Path
from typing import Any

from hal import health, ipc
from hal.fmt import format_alert_line

HOOK_NAME = "hal-health"
HOOK_COMMAND = "hal hook"
HOOK_TIMEOUT_SEC = 5
MAX_HOOK_ALERTS = 5

_PRE_INVOCATION_EVENTS = frozenset({"preinvocation", "pre-invocation", "pre_invocation"})
_STOP_EVENTS = frozenset({"stop"})


def run_hook(action: str = "", raw_stdin: str | None = None) -> dict[str, Any]:
    """Dispatch `hal hook [pre-invocation|stop|install]` and return the JSON payload."""
    normalized = action.strip().lower()
    if normalized == "install":
        return install_hooks()

    payload = _parse_payload(raw_stdin)
    event = normalized or str(payload.get("hookEventName") or "").strip().lower()
    if event in _PRE_INVOCATION_EVENTS:
        return handle_pre_invocation(payload)
    if event in _STOP_EVENTS:
        return handle_stop(payload)
    return {}


def install_hooks(home: Path | None = None) -> dict[str, Any]:
    """Idempotently register `hal-health` in Antigravity's hooks.json (and T3 provider dirs)."""
    root = home or Path.home()
    primary = root / ".gemini/config/hooks.json"
    _merge_hook_file(primary)

    linked: list[str] = []
    t3_providers = root / ".t3/userdata/providers/antigravity"
    if t3_providers.is_dir():
        for provider_dir in sorted(t3_providers.iterdir()):
            cfg_dir = provider_dir / "config"
            if not cfg_dir.is_dir():
                continue
            target = cfg_dir / "hooks.json"
            if target.is_symlink() or not target.exists():
                if target.is_symlink():
                    target.unlink()
                target.symlink_to(primary)
            else:
                _merge_hook_file(target)
            linked.append(str(target))

    return {"ok": True, "hook": HOOK_NAME, "config": str(primary), "linked": linked}


def handle_pre_invocation(payload: dict[str, Any]) -> dict[str, Any]:
    """Inject a systemMessage only when new desktop errors appear during this turn."""
    state_path = _cursor_path(payload)
    state = _load_state(state_path)
    invocation_num = _as_int(payload.get("invocationNum"), default=0)
    alerts = _collect_new_errors(state, baseline_only=(invocation_num <= 0))
    _save_state(state_path, state)
    if not alerts:
        return {}
    return {
        "injectSteps": [
            {
                "systemMessage": {
                    "systemMessage": _format_alert_message(alerts),
                }
            }
        ]
    }


def handle_stop(payload: dict[str, Any]) -> dict[str, Any]:
    """Block turn completion once if brand-new desktop errors landed right before stopping."""
    if payload.get("continuationActive"):
        return {}
    reason = str(payload.get("terminationReason") or "NO_TOOL_CALL")
    if reason != "NO_TOOL_CALL":
        return {}
    state_path = _cursor_path(payload)
    state = _load_state(state_path)
    alerts = _collect_new_errors(state, baseline_only=False)
    _save_state(state_path, state)
    if not alerts:
        return {}
    return {"decision": "continue", "reason": _format_alert_message(alerts)}


def _hook_entry() -> dict[str, Any]:
    handler = {"type": "command", "command": HOOK_COMMAND, "timeout": HOOK_TIMEOUT_SEC}
    return {
        "PreInvocation": [handler],
        "Stop": [handler],
    }


def _merge_hook_file(path: Path) -> None:
    existing: dict[str, Any] = {}
    if path.is_file():
        try:
            loaded = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                existing = loaded
        except (OSError, json.JSONDecodeError):
            existing = {}
    existing[HOOK_NAME] = _hook_entry()
    _write_json_atomic(path, existing)


def _parse_payload(raw_stdin: str | None) -> dict[str, Any]:
    text = raw_stdin
    if text is None:
        if sys.stdin.isatty():
            return {}
        try:
            text = sys.stdin.read()
        except OSError:
            return {}
    if not text or not text.strip():
        return {}
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError:
        return {}
    return parsed if isinstance(parsed, dict) else {}


def _as_int(value: Any, *, default: int) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def _cursor_path(payload: dict[str, Any]) -> Path:
    artifact_dir = str(payload.get("artifactDirectoryPath") or "").strip()
    if artifact_dir:
        return Path(artifact_dir) / "scratch" / ".hal-hook-cursor.json"
    conv_id = str(payload.get("conversationId") or "default").strip() or "default"
    digest = hashlib.sha256(conv_id.encode("utf-8")).hexdigest()[:16]
    return ipc.runtime_dir() / f"hal-hook-{digest}.json"


def _load_state(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {}
    return data if isinstance(data, dict) else {}


def _save_state(path: Path, state: dict[str, Any]) -> None:
    with contextlib.suppress(OSError):
        _write_json_atomic(path, state)


def _write_json_atomic(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def _alert_key(alert: dict[str, Any]) -> str:
    return f"{alert.get('source', '')}|{alert.get('location', '')}|{alert.get('message', '')}"


def _emergency_monitor_alerts() -> list[dict[str, Any]]:
    raw = ipc.hypr_socket_query("j/monitors")
    if not raw:
        return []
    try:
        monitors = json.loads(raw)
    except json.JSONDecodeError:
        return []
    flagged = health.config_error_monitors(monitors)
    if not flagged:
        return []
    return [
        {
            "source": "hyprland",
            "severity": "error",
            "location": "hyprland:emergency",
            "message": f"Hyprland CONFIGERROR banner active on {', '.join(flagged)}",
            "count": 1,
        }
    ]


def _only_errors(alerts: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return [alert for alert in alerts if alert.get("severity") == "error"]


def _collect_new_errors(state: dict[str, Any], *, baseline_only: bool) -> list[dict[str, Any]]:
    hypr_errors = _only_errors(health.collect_alerts(None, include_hypr=True))
    emergency_errors = _emergency_monitor_alerts()

    if baseline_only or "offset" not in state:
        cursor = health.AlertCursor(from_end=True)
        offset, ino = cursor.snapshot()
        reported = [_alert_key(alert) for alert in emergency_errors]
        state.update(
            {
                "offset": offset,
                "ino": ino,
                "hypr_seen": [_alert_key(alert) for alert in hypr_errors],
                "reported": reported,
            }
        )
        return emergency_errors

    cursor = health.AlertCursor(from_end=False)
    cursor.restore(_as_int(state.get("offset"), default=0), state.get("ino"))
    runtime_errors = _only_errors(cursor.read_new())
    offset, ino = cursor.snapshot()

    prev_hypr = set(state.get("hypr_seen") or [])
    new_hypr = [alert for alert in hypr_errors if _alert_key(alert) not in prev_hypr]
    reported_set = set(state.get("reported") or [])

    combined = health.merge_alerts(emergency_errors, new_hypr, runtime_errors)
    fresh = [alert for alert in combined if _alert_key(alert) not in reported_set]
    for alert in fresh:
        reported_set.add(_alert_key(alert))

    state.update(
        {
            "offset": offset,
            "ino": ino,
            "hypr_seen": [_alert_key(alert) for alert in hypr_errors],
            "reported": sorted(reported_set),
        }
    )
    return fresh


def _format_alert_message(alerts: list[dict[str, Any]]) -> str:
    shown = alerts[:MAX_HOOK_ALERTS]
    lines = ["HAL live desktop alert (new during this turn):"]
    lines.extend(f"- {format_alert_line(alert)}" for alert in shown)
    extra = len(alerts) - len(shown)
    if extra > 0:
        lines.append(f"- ... and {extra} more (run `hal health` for full details)")
    lines.append("Resolve these live desktop errors and confirm `hal health` is clean before finishing.")
    return "\n".join(lines)


if __name__ == "__main__":
    print(json.dumps(run_hook(sys.argv[1] if len(sys.argv) > 1 else "")))
