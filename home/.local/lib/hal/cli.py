"""CLI argument parsing and subcommand dispatch for hal."""

from __future__ import annotations

import difflib
import json
import os
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from hal import VERSION, HalError, health, hypr, ipc, sandbox, shell, system
from hal.fmt import Style, print_alerts, print_result
from hal.help import (
    COMMAND_BY_NAME,
    LIBEXEC_PASSTHROUGH,
    MODE_SHORTHANDS,
    complete_topic,
    read_zsh_completion,
    render_list,
    render_main_help,
    render_target_help,
    resolve_command,
)

_VALUE_FLAGS = {"--geom", "--monitor", "--output", "--lang", "--count", "--color"}
_INLINE_PREFIXES = tuple(f"{flag}=" for flag in (*sorted(_VALUE_FLAGS), "--window"))
_ALERT_SKIP_COMMANDS = {"health", "debug", "state", "reload"}


@dataclass
class ParsedArgs:
    positional: list[str] = field(default_factory=list)
    as_json: bool = False
    confirm: bool = False
    options: dict[str, str] = field(default_factory=dict)


def _consume_flag(argv: list[str], idx: int, parsed: ParsedArgs) -> int | None:
    arg = argv[idx]
    if arg in {"-j", "--json"}:
        parsed.as_json = True
        return 1
    if arg == "--confirm":
        parsed.confirm = True
        return 1
    if arg in {"--clipboard", "--list", "--when-done", "--no-lock"}:
        parsed.options[arg[2:]] = "1"
        return 1
    if arg == "--window":
        has_val = idx + 1 < len(argv) and not argv[idx + 1].startswith("-")
        parsed.options["window"] = argv[idx + 1] if has_val else ""
        return 2 if has_val else 1
    if arg in _VALUE_FLAGS:
        if idx + 1 >= len(argv):
            raise HalError(f"option '{arg}' requires a value", code=2)
        parsed.options[arg[2:]] = argv[idx + 1]
        return 2
    if arg.startswith(_INLINE_PREFIXES):
        key, val = arg[2:].split("=", 1)
        parsed.options[key] = val
        return 1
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


def _dispatch_power(rest: list[str], confirm: bool, options: dict[str, str]) -> Any:
    return system.op_power(
        _arg(rest, 0, "status"),
        confirm=confirm,
        when_done="when-done" in options,
        lock="no-lock" not in options,
    )


def _split_run_invocation(argv: list[str]) -> tuple[list[str], list[str]] | None:
    """Detect `hal [leading global opts] run <args...>` before child flags are parsed."""
    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg in {"-j", "--json", "--list", "-V", "--version", "-h", "--help"}:
            idx += 1
        elif arg == "--color":
            idx += 2
        elif arg.startswith("--color="):
            idx += 1
        elif arg.startswith("-"):
            return None
        else:
            return (argv[:idx], argv[idx + 1 :]) if arg.lower() == "run" else None
    return None


def _parse_run_options(rest: list[str]) -> tuple[bool, str | None, str | None, list[str]]:
    opts: dict[str, str | None] = {"who": None, "why": None}
    pos = 0
    while pos < len(rest):
        tok = rest[pos]
        if tok == "--":
            return False, opts["who"], opts["why"], rest[pos + 1 :]
        if tok in {"-h", "--help"}:
            return True, None, None, []
        if tok in {"--who", "--why"}:
            if pos + 1 >= len(rest):
                raise HalError(f"option '{tok}' requires a value", code=2)
            opts[tok[2:]] = rest[pos + 1]
            pos += 2
        elif tok.startswith(("--who=", "--why=")):
            key, val = tok[2:].split("=", 1)
            opts[key] = val
            pos += 1
        elif tok.startswith("-"):
            raise HalError(f"unknown option '{tok}' for 'hal run' (put '--' before the command)", code=2)
        else:
            return False, opts["who"], opts["why"], rest[pos:]
    return False, opts["who"], opts["why"], []


def _handle_run(prefix: list[str], rest: list[str]) -> int:
    try:
        lead = _extract_flags(prefix)
    except HalError as exc:
        return _print_error(exc, "-j" in prefix or "--json" in prefix, "auto")
    color_mode = lead.options.get("color", "auto")
    if any(arg in {"-h", "--help"} for arg in lead.positional):
        print(render_target_help("run", Style(color_mode)), end="")
        return 0
    try:
        want_help, who, why, cmd = _parse_run_options(rest)
        if want_help:
            print(render_target_help("run", Style(color_mode)), end="")
            return 0
        system.op_run(cmd, who=who, why=why)
    except HalError as exc:
        return _print_error(exc, lead.as_json, color_mode)
    return 0


def _early_dispatch(argv: list[str]) -> int | None:
    if len(argv) >= 2 and argv[0] == "_complete":
        for line in complete_topic(argv[1]):
            print(line)
        return 0
    run_split = _split_run_invocation(argv)
    if run_split is not None:
        return _handle_run(*run_split)
    return None


def _dispatch_eval(rest: list[str]) -> Any:
    if not rest:
        raise HalError("eval requires a Lua expression", code=2)
    return {"output": ipc.hypr_eval(" ".join(rest))}


def _dispatch(cmd: str, rest: list[str], *, confirm: bool, options: dict[str, str]) -> tuple[bool, Any]:
    if cmd in MODE_SHORTHANDS:
        return True, shell.op_mode(cmd, _arg(rest, 0, "status"), _arg(rest, 1))
    handlers: dict[str, Any] = {
        "state": health.op_state,
        "health": health.op_health,
        "panel": lambda: shell.op_panel(_arg(rest, 0, "status"), _arg(rest, 1), _arg(rest, 2)),
        "mode": lambda: shell.op_mode(_arg(rest, 0, "status"), _arg(rest, 1, "status"), _arg(rest, 2)),
        "audio": lambda: _dispatch_audio(rest),
        "media": lambda: shell.op_media(_arg(rest, 0, "status"), _arg(rest, 1)),
        "brightness": lambda: shell.op_brightness(_arg(rest, 0, "status"), _arg(rest, 1)),
        "notif": lambda: shell.op_notif(_arg(rest, 0, "list"), _arg(rest, 1), _arg(rest, 2)),
        "window": lambda: hypr.op_window(_arg(rest, 0, "list"), _arg(rest, 1), _arg(rest, 2), _arg(rest, 3)),
        "workspace": lambda: hypr.op_workspace(_arg(rest, 0, "list"), _arg(rest, 1), _arg(rest, 2)),
        "monitor": lambda: hypr.op_monitor(_arg(rest, 0, "list"), _arg(rest, 1), _arg(rest, 2)),
        "look": lambda: shell.op_look(_arg(rest, 0, "status"), _arg(rest, 1)),
        "net": lambda: system.op_net(_arg(rest, 0, "status"), _arg(rest, 1), _arg(rest, 2)),
        "capture": lambda: _dispatch_capture(rest, options),
        "clipboard": lambda: system.op_clipboard(_arg(rest, 0, "list"), " ".join(rest[1:]) if _arg(rest, 0) == "copy" else _arg(rest, 1)),
        "keys": lambda: shell.op_keys(" ".join(rest)),
        "cmd": lambda: shell.op_cmd(_arg(rest, 0, "list"), _arg(rest, 1)),
        "app": lambda: shell.op_app(_arg(rest, 0, "list"), _arg(rest, 1), _arg(rest, 2)),
        "debug": lambda: health.op_debug(_arg(rest, 0, "status")),
        "prefs": lambda: shell.op_prefs(_arg(rest, 0, "list"), _arg(rest, 1), _arg(rest, 2)),
        "weather": lambda: shell.op_weather(_arg(rest, 0, "status")),
        "cloud": lambda: system.op_cloud(_arg(rest, 0, "list"), _arg(rest, 1), _arg(rest, 2)),
        "sys": lambda: system.op_sys(_arg(rest, 0, "info"), _arg(rest, 1)),
        "reload": lambda: health.op_reload(_arg(rest, 0, "quickshell")),
        "power": lambda: _dispatch_power(rest, confirm, options),
        "lock": lambda: system.op_power("lock"),
        "eval": lambda: _dispatch_eval(rest),
    }
    handler = handlers.get(cmd)
    return (True, handler()) if handler is not None else (False, None)


def _handle_meta(positional: list[str], options: dict[str, str], color_mode: str, want_help: bool) -> int | None:
    if any(arg in {"-V", "--version"} for arg in positional):
        print(f"hal {VERSION}")
        return 0
    if "list" in options:
        print(render_list(Style(color_mode)), end="")
        return 0
    if want_help:
        style = Style(color_mode)
        rendered = render_target_help(positional[0], style) if positional else None
        print(rendered if rendered is not None else render_main_help(style), end="")
        return 0
    return None


def _handle_help_cmd(rest: list[str], color_mode: str) -> int:
    style = Style(color_mode)
    if not rest:
        print(render_main_help(style), end="")
        return 0
    rendered = render_target_help(rest[0], style)
    if rendered is not None:
        print(rendered, end="")
        return 0
    err_style = Style(color_mode, stream=sys.stderr)
    print(f"{err_style.error}error:{err_style.reset} unknown command '{rest[0]}'", file=sys.stderr)
    return 2


def _exec_mcp(rest: list[str]) -> int:
    try:
        from hal.mcp_server import run_mcp_stdio
    except ModuleNotFoundError as exc:
        data_home = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")
        mcp_python = Path(os.environ.get("HAL_MCP_PYTHON") or data_home / "hal/mcp-venv/bin/python")
        if mcp_python.is_file() and os.access(mcp_python, os.X_OK):
            os.execv(str(mcp_python), [str(mcp_python), "-m", "hal.mcp_server", *rest])
        raise HalError("HAL MCP runtime not installed (run install/user.sh or 'hal mcp')") from exc
    run_mcp_stdio()
    return 0


def _handle_special(cmd: str, rest: list[str], options: dict[str, str]) -> int | None:
    if cmd == "mcp":
        return _exec_mcp(rest)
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


def _print_error(exc: HalError, as_json: bool, color_mode: str) -> int:
    if as_json:
        print(json.dumps({"ok": False, "error": str(exc)}))
    else:
        err_style = Style(color_mode, stream=sys.stderr)
        print(f"{err_style.error}error:{err_style.reset} {exc}", file=sys.stderr)
        if exc.tip:
            print(f"\n  {err_style.header}tip:{err_style.reset} {exc.tip}", file=sys.stderr)
    return exc.code


def _run_dispatched(cmd: str, rest: list[str], parsed: ParsedArgs, raw_cmd: str, color_mode: str) -> int:
    is_reload = cmd == "reload" or (cmd == "sys" and _arg(rest, 0).lower() == "reload")
    cursor = health.AlertCursor(from_end=True) if (not is_reload and cmd not in _ALERT_SKIP_COMMANDS) else None
    matched, result = _dispatch(cmd, rest, confirm=parsed.confirm, options=parsed.options)
    if not matched:
        candidates = list(COMMAND_BY_NAME.keys()) + list(LIBEXEC_PASSTHROUGH.keys()) + sorted(MODE_SHORTHANDS)
        close = difflib.get_close_matches(raw_cmd.lower(), candidates, n=1, cutoff=0.6)
        tip = f"a similar command exists: '{close[0]}'" if close else "run 'hal --help' to see available commands"
        raise HalError(f"unknown command '{raw_cmd}'", code=2, tip=tip)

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


def _extract_leading_globals(argv: list[str]) -> tuple[bool, str, list[str]]:
    """Strip leading global flags (-j/--json/--color) before a raw-passthrough subcommand."""
    as_json = False
    color_mode = "auto"
    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg in {"-j", "--json"}:
            as_json = True
            idx += 1
        elif arg == "--color" and idx + 1 < len(argv):
            color_mode = argv[idx + 1]
            idx += 2
        elif arg.startswith("--color="):
            color_mode = arg.split("=", 1)[1]
            idx += 1
        else:
            break
    return as_json, color_mode, argv[idx:]


def _run_sandbox_cli(argv: list[str]) -> int | None:
    as_json, color_mode, tail = _extract_leading_globals(argv)
    if not tail or resolve_command(tail[0]) != "sandbox":
        return None
    sub_args = tail[1:]
    if not sub_args or (sub_args[0] in {"-h", "--help"}):
        print(render_target_help("sandbox", Style(color_mode)), end="")
        return 0
    if sub_args[0].lower() != "exec":
        filtered: list[str] = []
        for token in sub_args:
            if token in {"-j", "--json"}:
                as_json = True
            else:
                filtered.append(token)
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


def main(argv: list[str]) -> int:
    early_rc = _early_dispatch(argv)
    if early_rc is None:
        early_rc = _run_sandbox_cli(argv)
    if early_rc is not None:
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
    meta_rc = _handle_meta(positional, parsed.options, color_mode, want_help)
    if meta_rc is not None:
        return meta_rc

    raw_cmd = positional[0] if positional else "state"
    cmd = resolve_command(raw_cmd)
    rest = positional[1:]
    if cmd == "help":
        return _handle_help_cmd(rest, color_mode)

    try:
        special_rc = _handle_special(cmd, rest, parsed.options)
        if special_rc is not None:
            return special_rc
        return _run_dispatched(cmd, rest, parsed, raw_cmd, color_mode)
    except HalError as exc:
        return _print_error(exc, parsed.as_json, color_mode)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
