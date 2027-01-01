"""Shared helpers for Python unit tests."""

import importlib.machinery
import importlib.util
import json
import os
import sys
import tomllib
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

REPO = Path(__file__).resolve().parents[3]
LIB_DIR = REPO / "home/.local/lib/dotfiles"
HAL_LIB_DIR = REPO / "home/.local/lib"
BIN_DIR = REPO / "home/.local/bin"
LIBEXEC_DIR = REPO / "home/.local/libexec/hal"

for _p in (str(LIB_DIR), str(HAL_LIB_DIR)):
    if _p not in sys.path:
        sys.path.insert(0, _p)


def load_module(name: str, path: Path):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.machinery.ModuleSpec(name, loader, origin=str(path))
    spec.has_location = True
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def _read_toml(path: Path) -> dict:
    with path.open("rb") as f:
        return tomllib.load(f)


def _read_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def require_or_skip(test: unittest.TestCase, reason: str) -> None:
    if os.environ.get("HAL_REQUIRE_ALL_TOOLS") == "1":
        test.fail(f"required by HAL_REQUIRE_ALL_TOOLS=1: {reason}")
    test.skipTest(reason)


def _mcp_python(test: unittest.TestCase) -> Path:
    mcp_py = Path(
        os.environ.get("HAL_MCP_PYTHON")
        or (Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share") / "hal/mcp-venv/bin/python")
    )
    if not mcp_py.is_file():
        require_or_skip(test, "FastMCP venv not installed in this environment")
    return mcp_py

