"""CLI argument parsing and subcommand dispatch for hal."""

from __future__ import annotations

import difflib
import json
import os
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from hal import VERSION, HalError, agents, health, hooks, hypr, ipc, now, sandbox, shell, system
from hal.fmt import Style, print_alerts, print_result
from hal.help import (
    COMMAND_BY_NAME,
    LIBEXEC_PASSTHROUGH,
    LOOK_SHORTHANDS,
    MODE_SHORTHANDS,
    complete_topic,
    read_zsh_completion,
    render_list,
    render_main_help,
    render_target_help,
    resolve_command,
)

_VALUE_FLAGS = {"--geom", "--monitor", "--output", "--lang", "--count", "--color", "--name", "--target"}
_ALERT_SKIP_COMMANDS = {"health", "debug", "state", "reload", "hook"}
_CLI_READ_ACTIONS = frozenset({"", "status", "list", "active", "info", "get", "layout", "log", "scan", "defaults", "hidden-apps", "battery", "updates"})
ALERT_SETTLE_SEC = 0.15

# Declarative positional command dispatch: cmd -> (module, op_attr, arg_defaults).
_POS_DISPATCH: dict[str, tuple[Any, str, tuple[str, ...]]] = {
    "state": (health, "op_state", ()),
    "health": (health, "op_health", ()),
    "panel": (shell, "op_panel", ("status", "", "")),
    "mode": (shell, "op_mode", ("status", "status", "")),
    "media": (shell, "op_media", ("status", "")),
    "brightness": (shell, "op_brightness", ("status", "")),
    "notif": (shell, "op_notif", ("list", "", "")),
    "window": (hypr, "op_window", ("list", "", "", "")),
    "workspace": (hypr, "op_workspace", ("list", "", "")),
    "monitor": (hypr, "op_monitor", ("list", "", "")),
    "look": (shell, "op_look", ("status", "")),
    "net": (system, "op_net", ("status", "", "")),
    "cmd": (shell, "op_cmd", ("list", "")),
    "app": (shell, "op_app", ("list", "", "")),
    "debug": (health, "op_debug", ("status",)),
    "prefs": (shell, "op_prefs", ("list", "", "")),
    "weather": (shell, "op_weather", ("status",)),
    "cloud": (system, "op_cloud", ("list", "", "")),
    "sys": (system, "op_sys", ("info", "")),
    "reload": (health, "op_reload", ("quickshell",)),
}


@dataclass
class ParsedArgs:
    positional: list[str] = field(default_factory=list)
    as_json: bool = False
    confirm: bool = False
    options: dict[str, str] = field(default_factory=dict)


def _read_opt(argv: list[str], idx: int, flags: set[str], *, require_value: bool = True) -> tuple[str, str, int] | None:
    tok = argv[idx]
    if tok in flags:
        if idx + 1 >= len(argv):
            if require_value:
                raise HalError(f"option '{tok}' requires a value", code=2)
            return None
        return tok[2:], argv[idx + 1], 2
    flag, eq, val = tok.partition("=")
    return (flag[2:], val, 1) if eq and flag in flags else None


def _consume_flag(argv: list[str], idx: int, parsed: ParsedArgs) -> int | None:
    arg = argv[idx]
    if arg in {"-j", "--json"}:
        parsed.as_json = True
        return 1
    if arg == "--confirm":
        parsed.confirm = True
        return 1
    if arg in {"--clipboard", "--list", "--when-done", "--no-lock", "--next"}:
        parsed.options[arg[2:]] = "1"
        return 1
    if arg == "--window":
        has_val = idx + 1 < len(argv) and not argv[idx + 1].startswith("-")
        parsed.options["window"] = argv[idx + 1] if has_val else ""
        return 2 if has_val else 1
    if (opt := _read_opt(argv, idx, _VALUE_FLAGS | {"--window"})) is not None:
        parsed.options[opt[0]] = opt[1]
        return opt[2]
    return None


def _extract_flags(argv: list[str]) -> ParsedArgs:
    parsed = ParsedArgs()
    idx = 0
    while idx < len(argv):
        step = _consume_flag(argv, idx, parsed)
        if step is None:
            parsed.positional.append(argv[idx])
            idx += 1
        else:
            idx += step
    return parsed


def _arg(rest: list[str], idx: int, default: str = "") -> str:
    return rest[idx] if idx < len(rest) else default


def _print_help(target: str | None, color_mode: str, *, strict: bool = False) -> int:
    style = Style(color_mode)
    rendered = render_target_help(target, style) if target else render_main_help(style)
    if rendered is None:
        if strict:
            err_style = Style(color_mode, stream=sys.stderr)
            print(f"{err_style.error}error:{err_style.reset} unknown command '{target}'", file=sys.stderr)
            return 2
        rendered = render_main_help(style)
    print(rendered, end="")
    return 0


def _print_error(exc: HalError, as_json: bool, color_mode: str) -> int:
    if as_json:
        print(json.dumps({"ok": False, "error": str(exc)}))
    else:
        err_style = Style(color_mode, stream=sys.stderr)
        print(f"{err_style.error}error:{err_style.reset} {exc}", file=sys.stderr)
        if exc.tip:
            print(f"\n  {err_style.header}tip:{err_style.reset} {exc.tip}", file=sys.stderr)
    return exc.code


def _scan_leading_globals(argv: list[str]) -> tuple[bool, str, bool, list[str]]:
    """Strip leading global flags (-j/--json/-h/--help/--color) before raw-passthrough subcommands."""
    as_json, color_mode, want_help, idx = False, "auto", False, 0
    while idx < len(argv):
        arg = argv[idx]
        if arg in {"-j", "--json"}:
            as_json, idx = True, idx + 1
        elif arg in {"-h", "--help"}:
            want_help, idx = True, idx + 1
        elif (opt := _read_opt(argv, idx, {"--color"}, require_value=False)) is not None:
            color_mode, idx = opt[1], idx + opt[2]
        else:
            break
    return as_json, color_mode, want_help, argv[idx:]


def _parse_run_options(rest: list[str]) -> tuple[bool, str | None, str | None, list[str]]:
    opts: dict[str, str | None] = {"who": None, "why": None}
    pos = 0
    while pos < len(rest):
        tok = rest[pos]
        if tok == "--":
            return False, opts["who"], opts["why"], rest[pos + 1 :]
        if tok in {"-h", "--help"}:
            return True, None, None, []
        if (opt := _read_opt(rest, pos, {"--who", "--why"})) is not None:
            opts[opt[0]], pos = opt[1], pos + opt[2]
        elif tok.startswith("-"):
            raise HalError(f"unknown option '{tok}' for 'hal run' (put '--' before the command)", code=2)
        else:
            return False, opts["who"], opts["why"], rest[pos:]
    return False, opts["who"], opts["why"], []


def _handle_run(as_json: bool, color_mode: str, want_help: bool, rest: list[str]) -> int:
    if want_help:
        return _print_help("run", color_mode)
    try:
        sub_help, who, why, cmd = _parse_run_options(rest)
        if sub_help:
            return _print_help("run", color_mode)
        system.op_run(cmd, who=who, why=why)
    except HalError as exc:
        return _print_error(exc, as_json, color_mode)
    return 0


def _run_sandbox_cli(as_json: bool, color_mode: str, want_help: bool, sub_args: list[str]) -> int:
    if want_help or not sub_args or sub_args[0] in {"-h", "--help"}:
        return _print_help("sandbox", color_mode)
    if sub_args[0].lower() != "exec":
        filtered = [tok for tok in sub_args if tok not in {"-j", "--json"}]
        as_json = as_json or len(filtered) != len(sub_args)
        sub_args = filtered
    try:
        result, raw_rc = sandbox.op_sandbox(sub_args)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 0
    except HalError as exc:
        return _print_error(exc, as_json, color_mode)
    if raw_rc is not None:
        return raw_rc
    print_result("sandbox", result, as_json, color_mode)
    return 0


def _early_dispatch(argv: list[str]) -> int | None:
    if len(argv) >= 2 and argv[0] == "_complete":
        for line in complete_topic(argv[1]):
            print(line)
        return 0
    as_json, color_mode, want_help, tail = _scan_leading_globals(argv)
    if not tail:
        return None
    head = tail[0].lower()
    if head == "run":
        return _handle_run(as_json, color_mode, want_help, tail[1:])
    if resolve_command(head) == "sandbox":
        return _run_sandbox_cli(as_json, color_mode, want_help, tail[1:])
    return None


def _dispatch_audio(rest: list[str]) -> Any:
    if _arg(rest, 0) != "stream" or len(rest) < 3:
        return shell.op_audio(_arg(rest, 0, "status"), _arg(rest, 1), _arg(rest, 2))
    sub = rest[2].lower()
    if sub in {"mute", "on", "off", "toggle"}:
        return shell.op_audio("stream-mute", rest[1], _arg(rest, 3) if sub == "mute" else sub)
    if sub == "focus":
        return shell.op_audio("stream-focus", rest[1], "")
    if sub in {"vol", "volume"}:
        return shell.op_audio("stream-volume", rest[1], _arg(rest, 3))
    if sub.lstrip("+-").isdigit():
        return shell.op_audio("stream-volume", rest[1], sub)
    raise HalError(f"unknown stream action: {rest[2]} (expected <pct|±N>|mute|focus)", code=2)


def _dispatch_capture(rest: list[str], options: dict[str, str]) -> Any:
    kind = _arg(rest, 0, "screen")
    win_sel = options.get("window") if "window" in options else (_arg(rest, 1) if kind == "window" else None)
    return system.op_capture(
        kind,
        geom=options.get("geom"),
        monitor=options.get("monitor"),
        window=win_sel,
        output=options.get("output"),
        lang=options.get("lang"),
        to_clipboard="clipboard" in options,
    )


def _dispatch_eval(rest: list[str]) -> Any:
    if not rest:
        raise HalError("eval requires a Lua expression", code=2)
    return {"output": ipc.hypr_eval(" ".join(rest))}


_NOW_ACTIONS = frozenset({"status", "set", "done", "clear", "add", "next", "drop", "pull"})


def _dispatch_now(rest: list[str], options: dict[str, str]) -> Any:
    if not rest:
        return now.op_now("status")
    head = rest[0].lower()
    if head in _NOW_ACTIONS:
        return now.op_now(head, " ".join(rest[1:]), promote_next="next" in options)
    return now.op_now("set", " ".join(rest))


def _dispatch(cmd: str, rest: list[str], *, confirm: bool, options: dict[str, str]) -> tuple[bool, Any]:
    if cmd in MODE_SHORTHANDS:
        return True, shell.op_mode(cmd, _arg(rest, 0, "status"), _arg(rest, 1))
    if cmd in _POS_DISPATCH:
        mod, attr, defaults = _POS_DISPATCH[cmd]
        return True, getattr(mod, attr)(*(_arg(rest, i, d) for i, d in enumerate(defaults)))
    special: dict[str, Any] = {
        "audio": lambda: _dispatch_audio(rest),
        "capture": lambda: _dispatch_capture(rest, options),
        "clipboard": lambda: system.op_clipboard(_arg(rest, 0, "list"), " ".join(rest[1:]) if _arg(rest, 0) == "copy" else _arg(rest, 1)),
        "agents": lambda: agents.op_agents(
            _arg(rest, 0, "status"),
            _arg(rest, 1),
            _arg(rest, 2),
            " ".join(rest[3:]) if _arg(rest, 0).lower() == "set" else "",
            name=options.get("name", ""),
            target=options.get("target", ""),
        ),
        "keys": lambda: shell.op_keys(" ".join(rest)),
        "now": lambda: _dispatch_now(rest, options),
        "theme": lambda: shell.op_look("theme", rest[0]) if rest else shell.op_look("themes"),
        "accent": lambda: shell.op_look("accent", _arg(rest, 0)),
        "power": lambda: system.op_power(_arg(rest, 0, "status"), confirm=confirm, when_done="when-done" in options, lock="no-lock" not in options),
        "lock": lambda: system.op_power("lock"),
        "eval": lambda: _dispatch_eval(rest),
    }
    handler = special.get(cmd)
    return (True, handler()) if handler is not None else (False, None)


def _handle_meta(positional: list[str], options: dict[str, str], color_mode: str, want_help: bool) -> int | None:
    if any(arg in {"-V", "--version"} for arg in positional):
        print(f"hal {VERSION}")
        return 0
    if "list" in options:
        print(render_list(Style(color_mode)), end="")
        return 0
    if want_help:
        return _print_help(positional[0] if positional else None, color_mode)
    return None


def _exec_mcp(rest: list[str]) -> int:
    try:
        from hal.mcp_server import run_mcp_stdio
    except ModuleNotFoundError as exc:
        data_home = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")
        mcp_python = Path(os.environ.get("HAL_MCP_PYTHON") or data_home / "hal/mcp-venv/bin/python")
        if mcp_python.is_file() and os.access(mcp_python, os.X_OK):
            os.execv(str(mcp_python), [str(mcp_python), "-m", "hal.mcp_server", *rest])
        raise HalError("HAL MCP runtime not installed (run install.sh --only mcp or 'hal mcp')") from exc
    run_mcp_stdio()
    return 0


def _handle_special(cmd: str, rest: list[str], options: dict[str, str]) -> int | None:
    if cmd == "mcp":
        return _exec_mcp(rest)
    if cmd == "hook":
        print(json.dumps(hooks.run_hook(_arg(rest, 0))))
        return 0
    if cmd in LIBEXEC_PASSTHROUGH:
        script = ipc.libexec(LIBEXEC_PASSTHROUGH[cmd][0])
        os.execv(script, [script, *rest])
    if cmd == "completions":
        shell_name = (rest[0] if rest else "zsh").lower()
        if shell_name != "zsh":
            raise HalError(f"unsupported shell: {shell_name} (only 'zsh' is currently supported)", code=2)
        print(read_zsh_completion(), end="")
        return 0
    if cmd == "events":
        try:
            count = int(options.get("count") or "0")
        except ValueError as err:
            raise HalError("--count must be an integer", code=2) from err
        health.op_events(count)
        return 0
    return None


def _run_dispatched(cmd: str, rest: list[str], parsed: ParsedArgs, raw_cmd: str, color_mode: str) -> int:
    is_reload = cmd == "reload" or (cmd == "sys" and _arg(rest, 0).lower() == "reload")
    cursor = health.AlertCursor(from_end=True) if (not is_reload and cmd not in _ALERT_SKIP_COMMANDS) else None
    matched, result = _dispatch(cmd, rest, confirm=parsed.confirm, options=parsed.options)
    if not matched:
        candidates = list(COMMAND_BY_NAME) + list(LIBEXEC_PASSTHROUGH) + sorted(MODE_SHORTHANDS | LOOK_SHORTHANDS)
        close = difflib.get_close_matches(raw_cmd.lower(), candidates, n=1, cutoff=0.6)
        tip = f"a similar command exists: '{close[0]}'" if close else "run 'hal --help' to see available commands"
        raise HalError(f"unknown command '{raw_cmd}'", code=2, tip=tip)

    if cursor is not None and cmd != "sandbox" and _arg(rest, 0).lower() not in _CLI_READ_ACTIONS and ALERT_SETTLE_SEC > 0:
        time.sleep(ALERT_SETTLE_SEC)
    alerts = health.collect_alerts(cursor) if cursor is not None else []
    if isinstance(result, dict) and isinstance(result.get("alerts"), list):
        alerts = health.merge_alerts(result["alerts"], alerts)
    display = result
    if alerts and isinstance(result, dict):
        display = {**result, "alerts": alerts} if parsed.as_json else {k: v for k, v in result.items() if k != "alerts"}
    print_result(cmd, display, parsed.as_json, color_mode)
    if alerts:
        print_alerts(alerts, color_mode)
    if (cmd == "health" or is_reload) and isinstance(result, dict) and result.get("healthy") is False:
        return 1
    return 0


def main(argv: list[str]) -> int:
    if (early_rc := _early_dispatch(argv)) is not None:
        return early_rc

    try:
        parsed = _extract_flags(argv)
    except HalError as exc:
        return _print_error(exc, "-j" in argv or "--json" in argv, "auto")

    color_mode = parsed.options.get("color", "auto")
    if color_mode not in {"auto", "always", "never"}:
        err_style = Style("auto", stream=sys.stderr)
        print(
            f"{err_style.error}error:{err_style.reset} invalid value '{color_mode}' for '--color' (expected auto|always|never)",
            file=sys.stderr,
        )
        return 2

    want_help = any(arg in {"-h", "--help"} for arg in parsed.positional)
    positional = [arg for arg in parsed.positional if arg not in {"-h", "--help"}]
    if (meta_rc := _handle_meta(positional, parsed.options, color_mode, want_help)) is not None:
        return meta_rc

    if not positional and not parsed.as_json:
        return _print_help(None, color_mode)

    raw_cmd = positional[0] if positional else "state"
    cmd, rest = resolve_command(raw_cmd), positional[1:]
    if raw_cmd.lower() == "bluetooth":
        rest = ["bt", *rest]
    if cmd == "help":
        return _print_help(rest[0] if rest else None, color_mode, strict=bool(rest))

    try:
        if (special_rc := _handle_special(cmd, rest, parsed.options)) is not None:
            return special_rc
        return _run_dispatched(cmd, rest, parsed, raw_cmd, color_mode)
    except HalError as exc:
        return _print_error(exc, parsed.as_json, color_mode)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
