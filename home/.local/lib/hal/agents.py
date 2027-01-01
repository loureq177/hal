"""Agent-agnostic AI-Agent Attention Queue state (working / needs-you / done)."""

from __future__ import annotations

import contextlib
import fcntl
import json
import os
import time
from collections.abc import Generator
from pathlib import Path
from typing import Any

from hal import HalError, ipc

VALID_STATES = ("working", "needs-you", "done")
STATE_ORDER = {"needs-you": 0, "working": 1, "done": 2}
DONE_TTL_SEC = 24 * 3600


def state_path() -> Path:
    return ipc.runtime_dir() / "hal_agents.json"


@contextlib.contextmanager
def _lock() -> Generator[None, None, None]:
    rt = ipc.runtime_dir()
    rt.mkdir(parents=True, exist_ok=True)
    with open(rt / "hal_agents.lock", "a+", encoding="utf-8") as fh:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


def _read_map() -> dict[str, dict[str, Any]]:
    path = state_path()
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(raw, dict):
        return {}
    items = raw.get("byId") if isinstance(raw.get("byId"), dict) else {}
    now = time.time()
    out: dict[str, dict[str, Any]] = {}
    for aid, rec in items.items():
        if not isinstance(rec, dict):
            continue
        st = str(rec.get("state") or "")
        if st not in VALID_STATES:
            continue
        updated = float(rec.get("updatedAt") or 0)
        if st == "done" and updated > 0 and now - updated > DONE_TTL_SEC:
            continue
        out[str(aid)] = rec
    return out


def _format_label(working: int, needs_you: int, done: int) -> str:
    parts: list[str] = []
    if working > 0:
        parts.append(f"{working} working")
    if needs_you > 0:
        parts.append(f"{needs_you} needs you")
    if not parts and done > 0:
        parts.append(f"{done} done")
    return " · ".join(parts)


def _build_snapshot(by_id: dict[str, dict[str, Any]]) -> dict[str, Any]:
    items = sorted(
        by_id.values(),
        key=lambda r: (STATE_ORDER.get(str(r.get("state")), 9), -float(r.get("updatedAt") or 0), str(r.get("id") or "")),
    )
    working = sum(1 for r in items if r.get("state") == "working")
    needs_you = sum(1 for r in items if r.get("state") == "needs-you")
    done = sum(1 for r in items if r.get("state") == "done")
    return {
        "working": working,
        "needsYou": needs_you,
        "done": done,
        "total": len(items),
        "label": _format_label(working, needs_you, done),
        "items": items,
        "byId": by_id,
    }


def _write_map(by_id: dict[str, dict[str, Any]]) -> dict[str, Any]:
    snap = _build_snapshot(by_id)
    path = state_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(snap, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)
    return snap


def _public(snap: dict[str, Any]) -> dict[str, Any]:
    return {k: v for k, v in snap.items() if k != "byId"}


def _normalize_state(raw: str) -> str:
    st = (raw or "").strip().lower().replace("_", "-")
    aliases = {"needs": "needs-you", "need-you": "needs-you", "waiting": "needs-you", "running": "working", "finished": "done"}
    st = aliases.get(st, st)
    if st not in VALID_STATES:
        raise HalError(f"invalid agent state '{raw}' (expected working|needs-you|done)", code=2)
    return st


def op_agents(
    action: str = "status",
    agent_id: str = "",
    state: str = "",
    summary: str = "",
    *,
    name: str = "",
    target: str = "",
) -> dict[str, Any]:
    act = (action or "status").strip().lower()
    if act in {"status", "list"}:
        return _public(_build_snapshot(_read_map()))
    if act == "set":
        aid = agent_id.strip()
        if not aid:
            raise HalError("agent id is required (usage: hal agents set <ID> <working|needs-you|done> [SUMMARY])", code=2)
        st = _normalize_state(state)
        with _lock():
            by_id = _read_map()
            prev = by_id.get(aid, {})
            by_id[aid] = {
                "id": aid,
                "name": name.strip() or str(prev.get("name") or aid),
                "state": st,
                "summary": summary.strip(),
                "target": target.strip() or str(prev.get("target") or ""),
                "updatedAt": round(time.time(), 3),
                "source": os.environ.get("HAL_AGENT_SOURCE", "").strip() or str(prev.get("source") or ""),
            }
            return _public(_write_map(by_id))
    if act in {"remove", "rm", "dismiss"}:
        aid = agent_id.strip()
        if not aid:
            raise HalError("agent id is required to remove", code=2)
        with _lock():
            by_id = _read_map()
            by_id.pop(aid, None)
            return _public(_write_map(by_id))
    if act == "clear":
        scope = (agent_id or "done").strip().lower()
        if scope not in {"done", "all"}:
            raise HalError(f"unknown clear scope '{scope}' (expected done|all)", code=2)
        with _lock():
            by_id = {} if scope == "all" else {k: v for k, v in _read_map().items() if v.get("state") != "done"}
            return _public(_write_map(by_id))
    raise HalError(f"unknown agents action: {action} (expected status|list|set|remove|clear)", code=2)
