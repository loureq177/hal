"""CLI argument parsing and subcommand dispatch for hal."""

from __future__ import annotations

import difflib
import json
import os
import sys
import time
from dataclasses import dataclass, field
from typing import Any

from hal import VERSION, HalError, agents, health, hypr, ipc, sandbox, shell, system
from hal.fmt import Style, print_alerts, print_result
from hal.help import (
    COMMAND_BY_NAME,
    LIBEXEC_PASSTHROUGH,
    complete_topic,
    read_zsh_completion,
    render_list,
    render_main_help,
    render_target_help,
    resolve_command,
)

_VALUE_FLAGS = {"--geom", "--monitor", "--output", "--lang", "--color", "--name", "--goal", "--target"}
_ALERT_SKIP_COMMANDS = {"health", "debug", "state", "reload"}
_CLI_READ_ACTIONS = frozenset({"", "status", "list", "active", "get", "layout", "log", "scan", "defaults", "hidden-apps", "dump"})
ALERT_SETTLE_SEC = 0.15

# Declarative positional command dispatch: cmd -> (module, op_attr, arg_defaults).
_POS_DISPATCH: dict[str, tuple[Any, str, tuple[str, ...]]] = {
    "state": (health, "op_state", ()),
    "health": (health, "op_health", ()),
    "reload": (health, "op_reload", ("quickshell",)),
    "volume": (shell, "op_volume", ("status", "", "", "")),
    "microphone": (shell, "op_microphone", ("status", "")),
    "media": (shell, "op_media", ("status", "")),
    "brightness": (shell, "op_brightness", ("status", "")),
    "wallpaper": (shell, "op_wallpaper", ("status", "")),
    "record": (shell, "op_record", ("status", "")),
    "dictation": (shell, "op_dictation", ("status",)),
    "nightlight": (shell, "op_nightlight", ("status", "")),
    "awake": (shell, "op_awake", ("status",)),
    "battery": (shell, "op_battery", ("status", "")),
    "panel": (shell, "op_panel", ("status", "", "")),
    "notifications": (shell, "op_notifications", ("list", "", "")),
    "window": (hypr, "op_window", ("list", "", "", "")),
    "workspace": (hypr, "op_workspace", ("list", "", "")),
    "monitor": (hypr, "op_monitor", ("list", "", "")),
    "settings": (shell, "op_settings", ("list", "", "")),
    "weather": (shell, "op_weather", ("status",)),
    "cloud": (system, "op_cloud", ("list", "", "")),
    "debug": (health, "op_debug", ("status",)),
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
    if arg in {"--clipboard", "--list", "--when-done", "--no-lock"}:
        parsed.options[arg[2:]] = "1"
        return 1
    if arg in {"--window", "--completions"}:
        has_val = idx + 1 < len(argv) and not argv[idx + 1].startswith("-")
        default = "zsh" if arg == "--completions" else ""
        parsed.options[arg[2:]] = argv[idx + 1] if has_val else default
        return 2 if has_val else 1
    if (opt := _read_opt(argv, idx, _VALUE_FLAGS | {"--window", "--completions"})) is not None:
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
    if head == "sandbox":
        return _run_sandbox_cli(as_json, color_mode, want_help, tail[1:])
    return None


def _capture_kwargs(rest: list[str], options: dict[str, str], default_kind: str, *, as_json: bool) -> tuple[str, dict[str, Any]]:
    kind = _arg(rest, 0, default_kind)
    win_sel = options.get("window") if "window" in options else (_arg(rest, 1) if kind.lower() == "window" else None)
    return kind, {
        "geom": options.get("geom"),
        "monitor": options.get("monitor"),
        "window": win_sel,
        "to_clipboard": "clipboard" in options,
        "interactive_allowed": not as_json,
    }


def _dispatch(cmd: str, rest: list[str], parsed: ParsedArgs) -> tuple[bool, Any]:
    if cmd in _POS_DISPATCH:
        mod, attr, defaults = _POS_DISPATCH[cmd]
        return True, getattr(mod, attr)(*(_arg(rest, i, d) for i, d in enumerate(defaults)))
    opts = parsed.options

    def _run_screenshot() -> Any:
        kind, kw = _capture_kwargs(rest, opts, "screen", as_json=parsed.as_json)
        return system.op_screenshot(kind, output=opts.get("output"), **kw)

    def _run_ocr() -> Any:
        kind, kw = _capture_kwargs(rest, opts, "", as_json=parsed.as_json)
        return system.op_ocr(kind, lang=opts.get("lang"), **kw)

    special: dict[str, Any] = {
        "theme": lambda: shell.op_theme(_arg(rest, 0, "status"), _arg(rest, 1), tuple(rest[2:])),
        "screenshot": _run_screenshot,
        "ocr": _run_ocr,
        "focus": lambda: shell.op_focus(_arg(rest, 0, "status"), " ".join(rest[1:]), goal=opts.get("goal", "")),
        "timer": lambda: shell.op_timer(_arg(rest, 0, "status"), " ".join(rest[1:]), name=opts.get("name", "")),
        "network": lambda: system.op_network(_arg(rest, 0, "status"), _arg(rest, 1, "status"), _arg(rest, 2), tuple(rest[3:])),
        "apps": lambda: shell.op_apps(_arg(rest, 0, "list"), _arg(rest, 1), _arg(rest, 2), apply_args=tuple(rest[1:])),
        "clipboard": lambda: system.op_clipboard(_arg(rest, 0, "list"), " ".join(rest[1:]) if _arg(rest, 0) == "copy" else _arg(rest, 1)),
        "agents": lambda: agents.op_agents(
            _arg(rest, 0, "status"),
            _arg(rest, 1),
            _arg(rest, 2),
            " ".join(rest[3:]) if _arg(rest, 0).lower() == "set" else "",
            name=opts.get("name", ""),
            target=opts.get("target", ""),
        ),
        "keys": lambda: shell.op_keys(" ".join(rest)),
        "power": lambda: system.op_power(
            _arg(rest, 0, "status"),
            confirm=parsed.confirm,
            when_done="when-done" in opts,
            lock="no-lock" not in opts,
        ),
        "lock": lambda: system.op_power("lock"),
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
    if "completions" in options:
        shell_name = (options["completions"] or "zsh").lower()
        if shell_name != "zsh":
            raise HalError(f"unsupported shell: {shell_name} (only 'zsh' is currently supported)", code=2)
        print(read_zsh_completion(), end="")
        return 0
    if want_help:
        return _print_help(positional[0] if positional else None, color_mode)
    return None


def _handle_special(cmd: str, rest: list[str]) -> int | None:
    if cmd in LIBEXEC_PASSTHROUGH:
        script = ipc.libexec(LIBEXEC_PASSTHROUGH[cmd][0])
        os.execv(script, [script, *rest])
    return None


def _run_dispatched(cmd: str, rest: list[str], parsed: ParsedArgs, raw_cmd: str, color_mode: str) -> int:
    is_reload = cmd == "reload"
    cursor = health.AlertCursor(from_end=True) if (not is_reload and cmd not in _ALERT_SKIP_COMMANDS) else None
    matched, result = _dispatch(cmd, rest, parsed)
    if not matched:
        close = difflib.get_close_matches(raw_cmd.lower(), list(COMMAND_BY_NAME), n=1, cutoff=0.5)
        tip = f"a similar command exists: '{close[0]}'" if close else "run 'hal --help' to see available commands"
        raise HalError(f"unknown command '{raw_cmd}'", code=2, tip=tip)

    is_read = _arg(rest, 0).lower() in _CLI_READ_ACTIONS and not parsed.options
    if cursor is not None and cmd != "sandbox" and not is_read and ALERT_SETTLE_SEC > 0:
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
    try:
        if (meta_rc := _handle_meta(positional, parsed.options, color_mode, want_help)) is not None:
            return meta_rc
    except HalError as exc:
        return _print_error(exc, parsed.as_json, color_mode)

    if not positional and not parsed.as_json:
        return _print_help(None, color_mode)

    raw_cmd = positional[0] if positional else "state"
    cmd, rest = resolve_command(raw_cmd), positional[1:]
    if cmd == "help":
        return _print_help(rest[0] if rest else None, color_mode, strict=bool(rest))

    try:
        if (special_rc := _handle_special(cmd, rest)) is not None:
            return special_rc
        return _run_dispatched(cmd, rest, parsed, raw_cmd, color_mode)
    except HalError as exc:
        return _print_error(exc, parsed.as_json, color_mode)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
