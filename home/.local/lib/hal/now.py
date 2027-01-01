"""Local-first "Now" goal anchor, Next queue, and pluggable tracker hooks."""

from __future__ import annotations

import contextlib
import datetime
import fcntl
import json
import os
import subprocess
import tempfile
import threading
import time
from collections.abc import Generator
from pathlib import Path
from typing import Any

from hal import HalError, ipc

HOOK_NAMES = ("on-set", "on-done", "pull")
PULL_TIMEOUT_SEC = 5.0
MAX_QUEUE_ITEMS = 50


def state_path() -> Path:
    base = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    return base / "hal/now.json"


def hooks_dir() -> Path:
    base = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    return base / "hal/now-hooks"


def _today_iso() -> str:
    return datetime.date.today().isoformat()


def _now_ms() -> int:
    return int(time.time() * 1000)


def _normalize(raw: Any) -> dict[str, Any]:
    today = _today_iso()
    data = raw if isinstance(raw, dict) else {}
    now_text = str(data.get("now") or "").strip()
    since = int(data.get("since") or 0) if now_text else 0
    raw_next = data.get("next")
    next_list = raw_next if isinstance(raw_next, list) else []
    next_items = [item for entry in next_list if (item := str(entry or "").strip())][:MAX_QUEUE_ITEMS]
    done_date = str(data.get("doneDate") or "")
    done_today = max(0, int(data.get("doneToday") or 0)) if done_date == today else 0
    return {
        "now": now_text,
        "since": since,
        "next": next_items,
        "doneToday": done_today,
        "doneDate": today,
    }


def configured_hooks() -> list[str]:
    hdir = hooks_dir()
    return [name for name in HOOK_NAMES if (p := hdir / name).is_file() and os.access(p, os.X_OK)]


def _read_state(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return _normalize({})
    try:
        return _normalize(json.loads(path.read_text(encoding="utf-8")))
    except (OSError, ValueError, TypeError):
        return _normalize({})


def _write_state(path: Path, state: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps({**state, "hooks": configured_hooks()}, indent=2) + "\n"
    fd, tmp_name = tempfile.mkstemp(prefix=".now.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(payload)
        os.replace(tmp_name, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp_name)
        raise


@contextlib.contextmanager
def _locked_state() -> Generator[tuple[Path, dict[str, Any]], None, None]:
    path = state_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.with_suffix(".lock")
    with lock_path.open("a+", encoding="utf-8") as lf:
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
        yield path, _read_state(path)


def _fire_event_hook(name: str, payload: dict[str, Any]) -> None:
    script = hooks_dir() / name
    if not (script.is_file() and os.access(script, os.X_OK)):
        return
    env = {
        **os.environ,
        "HAL_NOW_EVENT": name.removeprefix("on-"),
        "HAL_NOW_TEXT": str(payload.get("text") or ""),
        "HAL_NOW_DONE_TODAY": str(payload.get("doneToday") or 0),
    }
    raw = json.dumps(payload) + "\n"

    def _run() -> None:
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            subprocess.run(
                [str(script)],
                input=raw,
                env=env,
                text=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=PULL_TIMEOUT_SEC,
                check=False,
            )

    threading.Thread(target=_run, daemon=True).start()


def _notify_shell() -> None:
    if os.environ.get("HAL_NOW_NO_SYNC") == "1":
        return
    if not (ipc.runtime_dir() / "quickshell").is_dir():
        return
    with contextlib.suppress(HalError):
        ipc.qs_hal("now", "reload", "", "", timeout=1.5)


def _parse_index(raw: str, length: int, *, default: int | None = None) -> int:
    text = raw.strip()
    if not text:
        if default is not None and length > 0:
            return default
        raise HalError("queue item index required (1-based)", code=2)
    if not text.isdigit():
        raise HalError(f"invalid queue index '{raw}' (expected 1..{max(1, length)})", code=2)
    idx = int(text) - 1
    if idx < 0 or idx >= length:
        raise HalError(f"queue index {raw} out of range (queue has {length} item(s))", code=2)
    return idx


def _parse_pull_output(raw: str) -> tuple[str | None, list[str]]:
    text = raw.strip()
    if not text:
        return None, []
    if text.startswith("{") or text.startswith("["):
        try:
            parsed = json.loads(text)
        except ValueError as exc:
            raise HalError(f"pull hook returned invalid JSON: {exc}") from exc
        if isinstance(parsed, dict):
            now_val = str(parsed["now"]).strip() if "now" in parsed and parsed["now"] is not None else None
            raw_next = parsed.get("next") if isinstance(parsed.get("next"), list) else []
            return now_val, [s for item in raw_next if (s := str(item or "").strip())][:MAX_QUEUE_ITEMS]
        if isinstance(parsed, list):
            return None, [s for item in parsed if (s := str(item or "").strip())][:MAX_QUEUE_ITEMS]
        raise HalError("pull hook JSON must be an object or array")
    lines = [line.strip() for line in text.splitlines() if line.strip()][:MAX_QUEUE_ITEMS]
    return None, lines


def _snapshot(state: dict[str, Any], **extra: Any) -> dict[str, Any]:
    return {**state, "hooks": configured_hooks(), **extra}


def _op_pull() -> dict[str, Any]:
    script = hooks_dir() / "pull"
    if not (script.is_file() and os.access(script, os.X_OK)):
        raise HalError(f"no executable pull hook at {script}")
    try:
        res = subprocess.run([str(script)], capture_output=True, text=True, timeout=PULL_TIMEOUT_SEC, check=False)
    except subprocess.TimeoutExpired as exc:
        raise HalError(f"pull hook timed out after {int(PULL_TIMEOUT_SEC)}s") from exc
    except OSError as exc:
        raise HalError(f"failed to run pull hook: {exc}") from exc
    if res.returncode != 0:
        err = (res.stderr or res.stdout or "").strip() or f"exit {res.returncode}"
        raise HalError(f"pull hook failed: {err}")
    pulled_now, pulled_next = _parse_pull_output(res.stdout)
    with _locked_state() as (path, state):
        if pulled_now is not None:
            state["now"] = pulled_now
            state["since"] = _now_ms() if pulled_now else 0
        elif not state["now"] and pulled_next:
            state["now"] = pulled_next[0]
            state["since"] = _now_ms()
            pulled_next = pulled_next[1:]
        state["next"] = pulled_next
        _write_state(path, state)
    _notify_shell()
    return _snapshot(state, pulled=True)


def _set_active(state: dict[str, Any], text: str, hooks: list[tuple[str, dict[str, Any]]]) -> None:
    state["now"] = text
    state["since"] = _now_ms()
    hooks.append(("on-set", {"event": "set", "text": text, "since": state["since"], "doneToday": state["doneToday"]}))


def _mut_set(state: dict[str, Any], arg: str, _promote: bool, hooks: list[tuple[str, dict[str, Any]]], _extra: dict[str, Any]) -> None:
    if not arg:
        raise HalError("goal text required for 'hal now set'", code=2)
    _set_active(state, arg, hooks)


def _mut_done(state: dict[str, Any], arg: str, promote: bool, hooks: list[tuple[str, dict[str, Any]]], extra: dict[str, Any]) -> None:
    if completed := state["now"]:
        state["doneToday"] += 1
        state["now"] = ""
        state["since"] = 0
        extra["completed"] = completed
        hooks.append(("on-done", {"event": "done", "text": completed, "doneToday": state["doneToday"]}))
    if (promote or arg.lower() == "next") and state["next"]:
        _set_active(state, state["next"].pop(0), hooks)


def _mut_clear(state: dict[str, Any], _arg: str, _promote: bool, _hooks: list[tuple[str, dict[str, Any]]], _extra: dict[str, Any]) -> None:
    state["now"] = ""
    state["since"] = 0


def _mut_add(state: dict[str, Any], arg: str, _promote: bool, _hooks: list[tuple[str, dict[str, Any]]], _extra: dict[str, Any]) -> None:
    if not arg:
        raise HalError("item text required for 'hal now add'", code=2)
    if len(state["next"]) >= MAX_QUEUE_ITEMS:
        raise HalError(f"Next queue is full ({MAX_QUEUE_ITEMS} items)")
    state["next"].append(arg)


def _mut_next(state: dict[str, Any], arg: str, _promote: bool, hooks: list[tuple[str, dict[str, Any]]], _extra: dict[str, Any]) -> None:
    if not state["next"]:
        raise HalError("Next queue is empty")
    chosen = state["next"].pop(_parse_index(arg, len(state["next"]), default=0))
    if state["now"]:
        state["next"].insert(0, state["now"])
    _set_active(state, chosen, hooks)


def _mut_drop(state: dict[str, Any], arg: str, _promote: bool, _hooks: list[tuple[str, dict[str, Any]]], extra: dict[str, Any]) -> None:
    extra["dropped"] = state["next"].pop(_parse_index(arg, len(state["next"])))


_MUTATORS = {
    "set": _mut_set,
    "done": _mut_done,
    "clear": _mut_clear,
    "add": _mut_add,
    "next": _mut_next,
    "drop": _mut_drop,
}


def op_now(action: str = "status", text: str = "", *, promote_next: bool = False) -> dict[str, Any]:
    act = (action or "status").strip().lower()
    if act == "status":
        return _snapshot(_read_state(state_path()))
    if act == "pull":
        return _op_pull()
    mutator = _MUTATORS.get(act)
    if mutator is None:
        raise HalError(f"unknown now action: {action} (expected status|set|done|clear|add|next|drop|pull)", code=2)

    hook_events: list[tuple[str, dict[str, Any]]] = []
    extra: dict[str, Any] = {}
    with _locked_state() as (path, state):
        mutator(state, (text or "").strip(), promote_next, hook_events, extra)
        _write_state(path, state)

    for hook_name, payload in hook_events:
        _fire_event_hook(hook_name, payload)
    _notify_shell()
    return _snapshot(state, **extra)
