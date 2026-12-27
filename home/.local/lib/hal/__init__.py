"""Core package for the hal CLI and MCP server."""

from __future__ import annotations

from pathlib import Path

try:
    VERSION = (Path(__file__).resolve().parents[4] / "VERSION").read_text(encoding="utf-8").strip()
except (IndexError, OSError):
    VERSION = "0.0.0-dev"

DESTRUCTIVE_POWER = {"suspend", "logout", "reboot", "poweroff"}


class HalError(Exception):
    def __init__(self, message: str, code: int = 1, tip: str = "") -> None:
        super().__init__(message)
        self.code = code
        self.tip = tip
