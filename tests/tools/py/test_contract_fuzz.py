"""Single-schema IPC/CLI/Help/MCP/Completion contract checks and deterministic property-based fuzzer."""

from __future__ import annotations

import ast
import contextlib
import io
import json
import os
import random
import re
import shutil
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

from _common import REPO

CONTRACT_PATH = REPO / "tests/ipc_contract.json"
HAL_IPC_QML = REPO / "home/.config/quickshell/HalIpc.qml"
HAL_COMPLETION = REPO / "home/.local/share/zsh/completions/_hal"
HAL_LIB_DIR = REPO / "home/.local/lib/hal"
MCP_SERVER_PY = HAL_LIB_DIR / "mcp_server.py"
APPLY_UI = REPO / "home/.local/libexec/hal/apply-ui"


def _load_contract() -> dict:
    return json.loads(CONTRACT_PATH.read_text(encoding="utf-8"))


def _parse_hal_ipc_handlers() -> dict[str, list[str]]:
    src = HAL_IPC_QML.read_text(encoding="utf-8")
    body = src.split("IpcHandler {", 1)[1]
    handlers: dict[str, list[str]] = {}
    for match in re.finditer(r"^\t\tfunction\s+([a-zA-Z0-9_]+)\(([^)]*)\)\s*:\s*string\s*\{", body, re.M):
        name, raw_params = match.group(1), match.group(2).strip()
        params = [p.split(":", 1)[0].strip() for p in raw_params.split(",") if p.strip()]
        handlers[name] = params
    return handlers


def _parse_mcp_tool_literals() -> dict[str, dict[str, list[str]]]:
    tree = ast.parse(MCP_SERVER_PY.read_text(encoding="utf-8"))
    tools: dict[str, dict[str, list[str]]] = {}
    for node in tree.body:
        if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            continue
        is_tool = any(
            isinstance(d, ast.Call)
            and isinstance(d.func, ast.Attribute)
            and d.func.attr == "tool"
            for d in node.decorator_list
        )
        if not is_tool:
            continue
        lits: dict[str, list[str]] = {}
        for arg in node.args.args:
            ann = arg.annotation
            if isinstance(ann, ast.Subscript) and isinstance(ann.value, ast.Name) and ann.value.id == "Literal":
                elts = ann.slice.elts if isinstance(ann.slice, ast.Tuple) else [ann.slice]
                lits[arg.arg] = [str(e.value) for e in elts if isinstance(e, ast.Constant)]
        tools[node.name] = lits
    return tools


def _parse_qs_hal_calls() -> list[tuple[str, int, str, int]]:
    calls: list[tuple[str, int, str, int]] = []
    for path in sorted(HAL_LIB_DIR.glob("*.py")):
        tree = ast.parse(path.read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if not isinstance(node, ast.Call):
                continue
            fn = node.func
            if isinstance(fn, ast.Attribute) and fn.attr == "qs_hal" and node.args:
                first = node.args[0]
                if isinstance(first, ast.Constant) and isinstance(first.value, str):
                    calls.append((path.name, node.lineno, first.value, len(node.args) - 1))
    return calls


class TestIpcCliContract(unittest.TestCase):
    """Verify HalIpc.qml <-> cli.py <-> help.py <-> mcp_server.py <-> _hal agree with tests/ipc_contract.json."""

    def test_hal_ipc_qml_matches_schema_and_all_python_callers(self):
        schema = _load_contract()["hal_ipc_handlers"]
        actual = _parse_hal_ipc_handlers()
        self.assertEqual(set(actual), set(schema), "HalIpc.qml handlers drifted from tests/ipc_contract.json")
        for name, spec in schema.items():
            self.assertEqual(actual[name], spec["params"], f"HalIpc.{name} parameter signature drifted")

        for filename, lineno, target, argc in _parse_qs_hal_calls():
            self.assertIn(target, schema, f"{filename}:{lineno} calls unknown HalIpc target {target!r}")
            expected_arity = len(schema[target]["params"])
            self.assertEqual(
                argc,
                expected_arity,
                f"{filename}:{lineno} calls qs_hal({target!r}) with {argc} args, expected {expected_arity}",
            )

    def test_help_cli_and_zsh_completion_agree_with_contract_schema(self):
        import hal.cli as cli
        import hal.help as hal_help

        contract = _load_contract()
        expected_cmds = contract["cli_commands"]
        help_cmds = {c.name: c for c in hal_help.COMMANDS}
        self.assertEqual(set(help_cmds), set(expected_cmds), "help.COMMANDS drifted from ipc_contract.json")

        for name, spec in expected_cmds.items():
            self.assertEqual(list(help_cmds[name].aliases), spec["aliases"], f"aliases drifted for {name}")
            for alias in (*spec["aliases"], *spec.get("extra_aliases", ())):
                self.assertEqual(hal_help.resolve_command(alias), name, f"resolve_command({alias!r}) != {name!r}")

        self.assertEqual(sorted(hal_help.MODE_SHORTHANDS), contract["shorthands"]["mode"])
        self.assertEqual(sorted(hal_help.LOOK_SHORTHANDS), contract["shorthands"]["look"])

        # Every non-special CLI command in help.COMMANDS must be handled by cli.py dispatch or passthrough.
        handled = (
            set(cli._POS_DISPATCH)
            | {"audio", "capture", "clipboard", "agents", "keys", "now", "theme", "accent", "power", "lock", "eval"}
            | set(hal_help.LIBEXEC_PASSTHROUGH)
            | {"mcp", "hook", "completions", "events", "run", "sandbox"}
        )
        missing_dispatch = set(expected_cmds) - handled
        self.assertEqual(missing_dispatch, set(), f"COMMANDS not wired in cli.py: {sorted(missing_dispatch)}")

        # Zsh completion `_hal` must list every top-level command, passthrough, and shorthand.
        comp_text = HAL_COMPLETION.read_text(encoding="utf-8")
        comp_cmds = set(re.findall(r"^\s+'([a-z0-9-]+):[^']+'$", comp_text, re.M))
        required_comp = (
            set(expected_cmds)
            | set(hal_help.LIBEXEC_PASSTHROUGH)
            | set(contract["shorthands"]["mode"])
            | set(contract["shorthands"]["look"])
            | set(contract["shorthands"]["power"])
            | {"help"}
        )
        self.assertEqual(comp_cmds, required_comp, "zsh _hal commands drifted from contract schema")

    def test_mcp_server_tools_and_enums_match_contract_schema(self):
        contract = _load_contract()
        actual_tools = _parse_mcp_tool_literals()
        expected_tools = contract["mcp_tools"]
        self.assertEqual(set(actual_tools), set(expected_tools), "mcp_server.py tools drifted from ipc_contract.json")
        for tool_name, expected_lits in expected_tools.items():
            self.assertEqual(actual_tools[tool_name], expected_lits, f"MCP tool {tool_name} Literal enums drifted")

        # Cross-check shared enums between CLI commands and MCP tools.
        self.assertEqual(expected_tools["hal_window"]["action"], contract["cli_commands"]["window"]["actions"])
        self.assertEqual(expected_tools["hal_panel"]["action"], contract["cli_commands"]["panel"]["actions"])
        self.assertEqual(expected_tools["hal_mode"]["domain"], contract["cli_commands"]["mode"]["domains"])
        self.assertEqual(expected_tools["hal_now"]["action"], contract["cli_commands"]["now"]["actions"])
        self.assertEqual(expected_tools["hal_notifications"]["action"], contract["cli_commands"]["notif"]["actions"])
        self.assertEqual(expected_tools["hal_power"]["action"], contract["cli_commands"]["power"]["actions"])
        self.assertEqual(expected_tools["hal_capture"]["kind"], contract["cli_commands"]["capture"]["kinds"])


class TestDeterministicPropertyFuzzer(unittest.TestCase):
    """Stdlib seeded property-based fuzzer for CLI, IPC/Lua quoting, monitor layout, and TOML config edits."""

    SEED = int(os.environ.get("HAL_FUZZ_SEED", "42"))

    def _adversarial_strings(self, rng: random.Random, count: int) -> list[str]:
        alphabet = list("abcXYZ0123456789-_./:=+ \t\n\"'\\[]{}()!@#$%^&*;<>?~`|") + ["\u00e9", "\u2603", "\U0001f525"]
        corpus = [
            "",
            " ",
            "-",
            "--",
            "--json",
            "--color=bogus",
            'a"b\\c\nd]]',
            '"; os.execute("id"); --',
            "0xdeadbeef",
            "-999999999",
            "999999999999999999",
            "NaN",
            "inf",
            "a" * 512,
        ]
        for _ in range(count):
            length = rng.randint(0, 32)
            corpus.append("".join(rng.choice(alphabet) for _ in range(length)))
        return corpus

    def test_fuzz_lua_quote_is_always_valid_lua_literal(self):
        import hal.ipc as ipc

        rng = random.Random(self.SEED)
        samples = self._adversarial_strings(rng, 120)
        lines = [f"local v_{i} = {ipc.lua_quote(s)}" for i, s in enumerate(samples)]
        if shutil.which("luac"):
            res = subprocess.run(["luac", "-p", "-"], input="\n".join(lines), text=True, capture_output=True, check=False)
            self.assertEqual(res.returncode, 0, f"lua_quote failed luac (seed={self.SEED}): {res.stderr}")
        for s in samples:
            q = ipc.lua_quote(s)
            self.assertTrue(q.startswith('"') and q.endswith('"'), f"seed={self.SEED} bad quote for {s!r}")

    def test_fuzz_cli_main_never_crashes_and_preserves_json_error_envelope(self):
        import hal.cli as cli
        import hal.health as health
        import hal.ipc as ipc

        rng = random.Random(self.SEED + 1)
        cmds = list(_load_contract()["cli_commands"]) + ["bogus", "", "--unknown", "focus", "theme", "lock"]
        tokens = self._adversarial_strings(rng, 60)

        with (
            mock.patch.object(ipc, "qs_hal", side_effect=ipc.HalError("mocked ipc offline")),
            mock.patch.object(ipc, "hypr_json", return_value=[]),
            mock.patch.object(ipc, "hypr_eval", return_value="ok"),
            mock.patch.object(ipc, "hypr_dispatch", return_value=None),
            mock.patch.object(ipc, "run", return_value=subprocess.CompletedProcess(["x"], 0, b"{}", b"")),
            mock.patch.object(ipc, "run_json", return_value={}),
            mock.patch.object(health, "collect_alerts", return_value=[]),
            mock.patch.object(cli, "ALERT_SETTLE_SEC", 0),
        ):
            for case_idx in range(180):
                cmd = rng.choice(cmds)
                if cmd in {"mcp", "update", "cleanup", "events", "run", "sandbox", "hook", "completions"}:
                    continue
                use_json = rng.random() < 0.5
                argv = (["--json"] if use_json else []) + [cmd] + [rng.choice(tokens) for _ in range(rng.randint(0, 3))]
                buf_out, buf_err = io.StringIO(), io.StringIO()
                with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
                    rc = cli.main(argv)
                self.assertIn(rc, (0, 1, 2), f"unexpected rc={rc} seed={self.SEED} case={case_idx} argv={argv!r}")
                if use_json and rc != 0 and buf_out.getvalue().strip():
                    payload = json.loads(buf_out.getvalue())
                    self.assertTrue(
                        "ok" in payload or "healthy" in payload,
                        f"seed={self.SEED} case={case_idx} bad json error: {payload!r}",
                    )

    def test_fuzz_parsers_and_destructive_power_guards(self):
        import hal.ipc as ipc
        import hal.sandbox as sb
        import hal.shell as shell
        import hal.system as system

        rng = random.Random(self.SEED + 2)
        for s in self._adversarial_strings(rng, 100):
            # parse_monitors: must either return valid positive MonitorSpecs or raise HalError.
            try:
                specs = sb.parse_monitors(s)
                for sp in specs:
                    self.assertGreaterEqual(sp.width, 320)
                    self.assertGreaterEqual(sp.height, 240)
                    self.assertGreater(sp.refresh_hz, 0)
                    self.assertGreater(sp.scale, 0)
            except sb.HalError:
                pass

            # _parse_focus_minutes: must return None or positive int.
            mins = shell._parse_focus_minutes(s)
            self.assertTrue(mins is None or (isinstance(mins, int) and mins >= 1))

        # Destructive power actions MUST raise HalError whenever confirm=False (zero accidental execution).
        for act in ("suspend", "logout", "reboot", "poweroff"):
            with self.assertRaises(ipc.HalError):
                system.op_power(act, confirm=False)

        # monitors_valid: random rectangles must never crash and must agree with overlap/gap geometry.
        for _ in range(100):
            n = rng.randint(0, 4)
            mons = [
                {
                    "name": f"M-{i}",
                    "x": rng.randint(-500, 4000),
                    "y": rng.randint(-500, 2000),
                    "width": rng.choice([0, 1280, 1920, 2560]),
                    "height": rng.choice([0, 720, 1080, 1440]),
                    "scale": rng.choice([0.0, 1.0, 1.25, 1.5, 2.0]),
                    "transform": rng.randint(0, 3),
                }
                for i in range(n)
            ]
            res = ipc.monitors_valid(mons)
            self.assertIsInstance(res.get("valid"), bool)

    def test_fuzz_apply_ui_toml_edits_never_corrupt_ui_toml(self):
        rng = random.Random(self.SEED + 3)
        with tempfile.TemporaryDirectory(prefix="fuzz-ui-") as td:
            cfg = Path(td) / "cfg"
            state = Path(td) / "state"
            shutil.copytree(REPO / "home/.config/ui", cfg / "ui")
            state.mkdir(parents=True)
            env = {**os.environ, "HOME": td, "XDG_CONFIG_HOME": str(cfg), "XDG_STATE_HOME": str(state)}

            cases = [
                "--set=rounding.window=12",
                "--set=rounding.window=999999",
                "--set=rounding.window=-5",
                "--set=rounding.window=not_an_int",
                "--set=spacing.edge_gaps=true",
                "--set=spacing.edge_gaps=maybe",
                "--set=colors.accent_blue=#89b4fa",
                "--set=colors.accent_blue=not-a-color",
                "--set=theme.name=dracula",
                "--set=theme.name=does_not_exist",
                '--set=font.family=JetBrains "Mono"',
                "--set=unknown.key=123",
                "--set=malformed_no_dot=1",
                "--reset=rounding.window",
                "--reset=unknown.key",
            ]
            for _ in range(25):
                k = rng.choice(["rounding.window", "border.size", "spacing.gaps_in", "colors.accent_blue", "bogus.x"])
                v = rng.choice(["0", "8", "-1", "abc", "#112233", "true", "false", 'a"b', "1.5"])
                cases.append(f"--set={k}={v}")

            for flag in cases:
                subprocess.run(["python3", str(APPLY_UI), flag, "--no-reload"], env=env, capture_output=True, text=True, check=False)
                # Invariant: ui.toml MUST remain valid TOML after every accepted or rejected invocation.
                raw = (cfg / "ui/ui.toml").read_text(encoding="utf-8")
                tomllib.loads(raw)
                ui_json = cfg / "quickshell/ui.json"
                if ui_json.is_file():
                    json.loads(ui_json.read_text(encoding="utf-8"))
