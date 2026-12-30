"""Quick Capture ("Brain Dump") inbox with pluggable forwarding hook and local fallback."""

from __future__ import annotations

import contextlib
import fcntl
import json
import os
import subprocess
import time
from collections.abc import Iterator
from datetime import datetime
from pathlib import Path
from typing import Any

from hal import HalError

HOOK_TIMEOUT_SEC = 10.0
MAX_RECENT = 20


def hook_path() -> Path:
    override = os.environ.get("HAL_CAPTURE_HOOK", "").strip()
    if override:
        return Path(override).expanduser()
    cfg = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    return cfg / "hal/capture-hook"


def inbox_file() -> Path:
    override = os.environ.get("HAL_INBOX_FILE", "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / "Inbox.md"


def state_dir() -> Path:
    base = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    return base / "hal"


def _has_executable_hook(path: Path) -> bool:
    return path.is_file() and os.access(path, os.X_OK)


def _display_path(path: Path) -> str:
    home = str(Path.home())
    raw = str(path)
    return "~" + raw[len(home) :] if raw.startswith(home + "/") else raw


@contextlib.contextmanager
def _lock(name: str) -> Iterator[None]:
    lock_dir = state_dir()
    lock_dir.mkdir(parents=True, exist_ok=True)
    with open(lock_dir / f"{name}.lock", "a+", encoding="utf-8") as fh:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


def _append_markdown(path: Path, text: str, stamp: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a", encoding="utf-8") as fh:
        fh.write(f"- [ ] {stamp} {text}\n")


def _recent_path() -> Path:
    return state_dir() / "inbox-recent.json"


def _load_recent() -> list[dict[str, Any]]:
    try:
        raw = json.loads(_recent_path().read_text(encoding="utf-8"))
        return [item for item in raw if isinstance(item, dict)][:MAX_RECENT] if isinstance(raw, list) else []
    except (OSError, ValueError):
        return []


def _record_recent(entry: dict[str, Any]) -> None:
    path = _recent_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    items = [entry, *_load_recent()][:MAX_RECENT]
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(items, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def _normalize_text(raw: str) -> str:
    text = " ".join(raw.split())
    if not text:
        raise HalError("capture text cannot be empty", code=2)
    return text


def _run_hook(hook: Path, text: str, stamp: str) -> str:
    env = {**os.environ, "HAL_CAPTURE_TEXT": text, "HAL_CAPTURE_TIME": stamp}
    try:
        res = subprocess.run(
            [str(hook)],
            input=f"{text}\n",
            env=env,
            capture_output=True,
            text=True,
            timeout=HOOK_TIMEOUT_SEC,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        backup = state_dir() / "inbox-failed.md"
        _append_markdown(backup, text, stamp)
        raise HalError(f"capture hook failed ({exc}); saved backup to {_display_path(backup)}") from exc
    if res.returncode != 0:
        backup = state_dir() / "inbox-failed.md"
        _append_markdown(backup, text, stamp)
        detail = (res.stderr or res.stdout or f"exit {res.returncode}").strip()
        raise HalError(f"capture hook failed ({detail}); saved backup to {_display_path(backup)}")
    return res.stdout.strip()


def status() -> dict[str, Any]:
    hook = hook_path()
    use_hook = _has_executable_hook(hook)
    target = hook if use_hook else inbox_file()
    return {
        "mode": "hook" if use_hook else "file",
        "target": str(target),
        "targetLabel": _display_path(target),
        "recent": _load_recent()[:5],
    }


def add(raw_text: str) -> dict[str, Any]:
    text = _normalize_text(raw_text)
    stamp = datetime.now().strftime("%Y-%m-%d %H:%M")
    hook = hook_path()
    with _lock("inbox"):
        if _has_executable_hook(hook):
            out = _run_hook(hook, text, stamp)
            entry = {"text": text, "time": stamp, "ts": int(time.time()), "mode": "hook", "target": str(hook)}
            _record_recent(entry)
            return {"saved": True, "mode": "hook", "target": str(hook), "targetLabel": _display_path(hook), "text": text, "output": out}
        dest = inbox_file()
        _append_markdown(dest, text, stamp)
        entry = {"text": text, "time": stamp, "ts": int(time.time()), "mode": "file", "target": str(dest)}
        _record_recent(entry)
        return {"saved": True, "mode": "file", "target": str(dest), "targetLabel": _display_path(dest), "text": text}


def op_inbox(action: str = "status", text: str = "") -> dict[str, Any]:
    act = (action or "status").strip().lower()
    if act == "status":
        return status()
    if act == "list":
        info = status()
        return {"mode": info["mode"], "target": info["target"], "targetLabel": info["targetLabel"], "items": _load_recent()}
    if act == "add":
        return add(text)
    raise HalError(f"unknown inbox action: {action} (expected status|list|add)", code=2)
