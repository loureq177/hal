#!/usr/bin/env python3
"""Inspect PipeWire audio sinks/sources for port availability, icons, and echo-cancel wrappers."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import sys
from typing import Any, NamedTuple

sys.dont_write_bytecode = True

ECHO_CANCEL_RE = re.compile(r"^echo[-_]cancel", re.IGNORECASE)


def active_port(node: dict[str, Any]) -> dict[str, Any] | None:
    ports = node.get("ports") or []
    active_name = node.get("active_port")
    if active_name:
        for p in ports:
            if p.get("name") == active_name:
                return p
    return ports[0] if ports else None


def is_port_available(node: dict[str, Any]) -> bool:
    """Return False when PipeWire/ALSA explicitly reports the active port (or all ports) unplugged."""
    ports = node.get("ports") or []
    if not ports:
        return True
    port = active_port(node)
    if port is not None:
        return str(port.get("availability", "")).lower() != "not available"
    return any(str(p.get("availability", "")).lower() != "not available" for p in ports)


def classify_icon(node: dict[str, Any], is_sink: bool) -> str:
    """Choose a LineIcons.js icon name from PipeWire port/form-factor/icon metadata."""
    props = node.get("properties") or {}
    port = active_port(node) or {}
    port_type = str(port.get("type") or "").lower()
    port_name = str(port.get("name") or "").lower()
    form_factor = str(props.get("device.form_factor") or props.get("device.form-factor") or "").lower()
    icon_name = str(props.get("device.icon_name") or props.get("device.icon-name") or "").lower()
    desc = str(node.get("description") or "").lower()

    if is_sink:
        if (
            port_type in ("headphones", "headset", "handsfree")
            or "headphone" in port_name
            or "headset" in port_name
            or form_factor in ("headphone", "headset", "hands-free")
            or "headphone" in icon_name
            or "headset" in icon_name
            or re.search(r"headphone|headset|earbud|airpod", desc)
        ):
            return "headphones"
        if (
            port_type in ("hdmi", "tv", "displayport")
            or "hdmi" in port_name
            or form_factor == "tv"
            or "display" in icon_name
        ):
            return "monitor"
        return "speaker"

    if (
        form_factor == "webcam"
        or "camera" in icon_name
        or "webcam" in icon_name
        or re.search(r"\b(webcam|camera)\b", desc)
    ):
        return "webcam"
    if port_type in ("headset", "handsfree") or form_factor in ("headset", "hands-free") or "headset" in icon_name:
        return "headphones"
    return "mic"


def pactl_json(kind: str) -> list[dict[str, Any]]:
    if not shutil.which("pactl"):
        return []
    try:
        res = subprocess.run(["pactl", "-f", "json", "list", kind], capture_output=True, text=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return []
    if res.returncode != 0 or not res.stdout.strip():
        return []
    try:
        data = json.loads(res.stdout)
    except json.JSONDecodeError:
        return []
    return data if isinstance(data, list) else []


def _is_virtual_node(props: dict[str, Any]) -> bool:
    return str(props.get("node.virtual", "")).lower() == "true"


def _link_group(props: dict[str, Any]) -> str:
    return str(props.get("node.link-group") or props.get("node.group") or "").strip()


def _is_echo_cancel_source(node: dict[str, Any]) -> bool:
    props = node.get("properties") or {}
    if not _is_virtual_node(props):
        return False
    group = _link_group(props)
    name = str(node.get("name") or "")
    return bool(ECHO_CANCEL_RE.match(group) or ECHO_CANCEL_RE.match(name))


def _is_sink_monitor_stream(props: dict[str, Any]) -> bool:
    return (
        str(props.get("stream.capture.sink", "")).lower() == "true"
        or str(props.get("stream.monitor", "")).lower() == "true"
    )


class _SourceIndex(NamedTuple):
    ec_by_group: dict[str, str]
    ec_names: set[str]
    by_index: dict[int, dict[str, Any]]
    by_target_key: dict[str, dict[str, Any]]


def _index_sources(sources: list[dict[str, Any]]) -> _SourceIndex:
    ec_by_group: dict[str, str] = {}
    ec_names: set[str] = set()
    by_index: dict[int, dict[str, Any]] = {}
    by_target_key: dict[str, dict[str, Any]] = {}

    for src in sources:
        name = str(src.get("name") or "")
        if not name or name.endswith(".monitor"):
            continue
        props = src.get("properties") or {}
        if _is_echo_cancel_source(src):
            ec_names.add(name)
            group = _link_group(props)
            if group:
                ec_by_group[group] = name
        if isinstance(src.get("index"), int):
            by_index[src["index"]] = src
        by_target_key[name] = src
        for key in ("object.serial", "object.id"):
            val = str(props.get(key) or "").strip()
            if val:
                by_target_key[val] = src

    return _SourceIndex(ec_by_group, ec_names, by_index, by_target_key)


def _match_echo_cancel_capture(stream: dict[str, Any], index: _SourceIndex, fallback_ec: str) -> str:
    props = stream.get("properties") or {}
    if _is_sink_monitor_stream(props):
        return ""
    ec_source = index.ec_by_group.get(_link_group(props), "")
    if ec_source:
        return ec_source
    stream_name = str(props.get("node.name") or "")
    return fallback_ec if fallback_ec and ECHO_CANCEL_RE.match(stream_name) else ""


def echo_cancel_wrapped_sources(
    sources: list[dict[str, Any]], source_outputs: list[dict[str, Any]]
) -> dict[str, str]:
    """Map raw Audio/Source names fed into an active echo-cancel capture stream to its virtual source."""
    index = _index_sources(sources)
    if not index.ec_names:
        return {}

    fallback_ec = next(iter(index.ec_names)) if len(index.ec_names) == 1 else ""
    wrapped: dict[str, str] = {}
    for stream in source_outputs:
        ec_source = _match_echo_cancel_capture(stream, index, fallback_ec)
        if not ec_source:
            continue
        linked_idx = stream.get("source")
        raw = index.by_index.get(linked_idx) if isinstance(linked_idx, int) else None
        if raw is None:
            target_obj = str((stream.get("properties") or {}).get("target.object") or "").strip()
            raw = index.by_target_key.get(target_obj) if target_obj else None
        if raw is None:
            continue
        raw_name = str(raw.get("name") or "")
        if raw_name and raw_name not in index.ec_names and not _is_virtual_node(raw.get("properties") or {}):
            wrapped[raw_name] = ec_source

    return wrapped


def inspect_devices() -> dict[str, dict[str, Any]]:
    result: dict[str, dict[str, Any]] = {}
    sinks = pactl_json("sinks")
    sources = pactl_json("sources")
    has_echo_cancel = any(_is_echo_cancel_source(s) for s in sources)
    wrapped_sources = echo_cancel_wrapped_sources(sources, pactl_json("source-outputs")) if has_echo_cancel else {}

    for is_sink, nodes in ((True, sinks), (False, sources)):
        for node in nodes:
            name = str(node.get("name") or "")
            if not name or (not is_sink and name.endswith(".monitor")):
                continue
            entry: dict[str, Any] = {
                "icon": classify_icon(node, is_sink=is_sink),
                "available": is_port_available(node),
            }
            if not is_sink and name in wrapped_sources:
                entry["wrappedBy"] = wrapped_sources[name]
            result[name] = entry
    return result


def main() -> int:
    print(json.dumps(inspect_devices()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
