#!/usr/bin/env python3
"""Static checker for Quickshell QML/JS (qmllint + runtime-safety hygiene) and Hyprland↔Quickshell seams.

Usage: qml_check.py <lint|seam> REPO
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True

# Known upstream Quickshell / Qt6 .qmltypes gaps where qmllint lacks metadata.
UPSTREAM_IGNORE = (
    'Member "values" not found on type "UntypedObjectModel"',
    'on type "QuickshellScreenInfo"',
    'on type "PopupAnchor"',
    'with type PopupAnchor',
    'Could not find property "item".',
    'Could not find property "edges".',
    'Could not find property "gravity".',
    'Could not find property "top".',
    'Component is missing required property modelData from GlobalShortcut',
    'not found on type "QQuickItem"',
    'with type QQuickItem',
    'Member "devicePixelRatio" not found on type "QObject"',
    'Type "BluetoothAdapter" of property "defaultAdapter" not found',
    'Property "adapter" has incomplete type "FileViewAdapter"',
    'Type rect is used but it is not resolved',
    'non-nullable type QuickshellScreenInfo',
    'Member "positionViewAtIndex" not found on type "QQuickFlickable"',
)

ENFORCED_TAGS = {
    "syntax",
    "Quick.layout-positioning",
    "id-shadows-member",
    "unused-imports",
    "confusing-expression-statement",
    "duplicate-property-binding",
    "read-only-property",
    "var-used-before-declaration",
    "incompatible-type",
    "unresolved-type",
    "missing-property",
    "redundant-optional-chaining",
    "required",
}

QMLLINT_LINE_RE = re.compile(r"^(?:Error|Warning|Info):\s+([^:]+):(\d+):(\d+):\s+(.*?)\s+\[([^\]]+)\]$")
SINGLETON_RE = re.compile(r"^\s*pragma\s+Singleton\b", re.M)
TYPED_PROP_RE = re.compile(r"^\s*(?:readonly\s+)?property\s+(?:int|real|double|bool|string)\s+\w+\s*:\s*(.+)$")

# Declarative per-line QML/JS hygiene rules: (pattern, message, qml_only, skip_file, unless_pattern).
_HYGIENE_RULES = tuple(
    (re.compile(pat), msg, qml_only, skip, re.compile(unless) if unless else None)
    for pat, msg, qml_only, skip, unless in (
        (r"\bconsole\.(log|debug|info)\b", "debug logging left in QML/JS", False, None, None),
        (r"\bfunction\s+(eval|arguments)\s*\(", "illegal QML method name (reserved in strict JS/QML)", False, None, None),
        (
            r"\.(matchAll|replaceAll|findLast|findLastIndex|toSorted|toReversed)\(|Object\.(fromEntries|hasOwn)|structuredClone\(",
            "ES2020+ JS API unsupported by Qt V4 engine",
            False, None, None,
        ),
        (r'"#[0-9a-fA-F]{3,8}"', "hardcoded hex color outside Theme.qml", True, "Theme.qml", None),
        (r"bezierCurve\s*:\s*\[", "hardcoded bezierCurve outside Theme.qml (use Theme.easeOutQuint)", True, "Theme.qml", None),
        (r'Quickshell\.env\("HOME"\)\s*\+\s*"/\.config\b', 'hardcoded HOME + "/.config" ignores XDG_CONFIG_HOME', True, None, r"XDG_CONFIG_HOME"),
        (
            r'Quickshell\.env\("HOME"\)\s*\+\s*"/\.local/(?:bin|libexec)\b',
            'hardcoded HOME + "/.local/bin|libexec" (use Commands.libexec or Commands.localBin)',
            True, "Commands.qml", None,
        ),
        (r"\blayer\.effect\s*:\s*Halo\b", "Halo used as layer.effect (paint Halo behind source so fractional scales stay sharp)", True, None, None),
        (r"\.lastIpcObject\.", "unguarded .lastIpcObject. access (guard with ?. for hotplug/startup safety)", True, None, None),
        (
            r"\bAudio\.(?:sink|source)\.(?:audio|ready)\b",
            "unguarded Audio.sink/source member access (use ?. because default PipeWire node is nullable)",
            True, None, r"Audio\.(?:sink|source)\?\.",
        ),
    )
)


def strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)
    return re.sub(r"(?m)(^|\s)//.*$", r"\1", text)


def read_text(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8")
    except (UnicodeDecodeError, OSError):
        return None


def repo_files(repo: Path) -> list[Path]:
    ls = subprocess.run(["git", "-C", str(repo), "ls-files", "-co", "--exclude-standard"], capture_output=True, text=True, check=True)
    return [repo / line for line in ls.stdout.splitlines() if (repo / line).is_file()]


def load_qs(qs: Path) -> tuple[dict[Path, str], dict[Path, str]]:
    qml = {p: strip_comments(p.read_text(encoding="utf-8")) for p in sorted(qs.rglob("*.qml"))}
    js = {p: strip_comments(p.read_text(encoding="utf-8")) for p in sorted(qs.rglob("*.js"))}
    return qml, js


def _require_tool(problems: list[str], tool: str) -> None:
    if os.environ.get("HAL_REQUIRE_ALL_TOOLS") == "1":
        problems.append(f"{tool} not found (required by HAL_REQUIRE_ALL_TOOLS=1)")


# --- lint --------------------------------------------------------------------


def find_qmllint() -> str | None:
    for c in ("/usr/lib/qt6/bin/qmllint", shutil.which("qmllint6"), shutil.which("qmllint")):
        if c and os.access(c, os.X_OK):
            return c
    return None


def _is_unguarded_optional_prop(line: str) -> bool:
    m = TYPED_PROP_RE.match(line)
    if not m:
        return False
    expr = m.group(1).strip()
    if "?." not in expr or "??" in expr or "||" in expr or re.search(r"\s\?\s", expr):
        return False
    lhs, rhs = expr.split("?.", 1)
    if re.search(r"===|!==|<=|>=|[<>]|!!|\b(?:Math|Number|String|Boolean|isFinite)\b|\.", lhs):
        return False
    return not re.search(r"===|!==|<=|>=|\?", rhs)


def _check_file_hygiene(path: Path, rel: str, text: str) -> list[str]:
    is_qml, problems = path.suffix == ".qml", []
    for lineno, line in enumerate(text.splitlines(), 1):
        for pat, msg, qml_only, skip_file, unless in _HYGIENE_RULES:
            if (qml_only and not is_qml) or path.name == skip_file:
                continue
            if pat.search(line) and (unless is None or not unless.search(line)):
                problems.append(f"{rel}:{lineno}: {msg}")
        if is_qml and _is_unguarded_optional_prop(line):
            problems.append(f"{rel}:{lineno}: typed property bound to optional chain without ?? fallback (may assign undefined)")
    return problems


def _write_qmldirs(dst: Path) -> None:
    # Synthesized in a temp copy because physical qmldir files collide with Quickshell's virtual qs:@/ loader.
    for d in [dst] + sorted(p for p in dst.rglob("*") if p.is_dir() and p.name not in ("icons", "shaders")):
        entries = [
            f"{'singleton ' if SINGLETON_RE.search(f.read_text(encoding='utf-8')) else ''}{f.stem} 1.0 {f.name}"
            for f in sorted(d.glob("*.qml"))
        ] + [f"{f.stem} 1.0 {f.name}" for f in sorted(d.glob("*.js"))]
        if entries:
            (d / "qmldir").write_text("\n".join(entries) + "\n", encoding="utf-8")


def _run_qmllint(qs: Path, qmllint: str) -> list[str]:
    problems: list[str] = []
    with tempfile.TemporaryDirectory(prefix="qmllint-") as tmp:
        dst = Path(tmp) / "quickshell"
        shutil.copytree(qs, dst)
        _write_qmldirs(dst)
        cmd = [qmllint, "-I", str(dst)]
        if Path("/usr/lib/qt6/qml").is_dir():
            cmd.extend(["-I", "/usr/lib/qt6/qml"])
        cmd.extend(sorted(str(p) for p in dst.rglob("*.qml")))
        res = subprocess.run(cmd, capture_output=True, text=True)
        prefix = str(dst) + "/"
        for raw in (res.stdout + "\n" + res.stderr).splitlines():
            m = QMLLINT_LINE_RE.match(raw)
            if not m:
                continue
            fpath, lineno, _col, msg, tag = m.groups()
            is_unmatched = tag == "unqualified" and "no matching signal found for handler" in msg
            if (tag not in ENFORCED_TAGS and not is_unmatched) or msg.startswith("Note:"):
                continue
            if not any(ign in msg for ign in UPSTREAM_IGNORE):
                problems.append(f"{fpath.removeprefix(prefix)}:{lineno}: [{tag}] {msg}")
    return problems


def _check_surface_perf_guards(repo: Path, qs: Path, qml: dict[Path, str]) -> list[str]:
    problems: list[str] = []
    blurred_ns = {"quickshell", "quickshell-panel"}
    for path, text in qml.items():
        rel = path.relative_to(qs).as_posix()
        ns_match = re.search(r'WlrLayershell\.namespace\s*:\s*"([^"]+)"', text)
        if ns_match and ns_match.group(1) in blurred_ns:
            for m in re.finditer(r"\banchors\s*\{", text):
                block = _brace_block(text, m.end())
                if all(re.search(rf"\b{edge}\s*:\s*true\b", block) for edge in ("top", "bottom", "left", "right")):
                    problems.append(
                        f"{rel}: blurred layer '{ns_match.group(1)}' must not anchor all 4 edges "
                        "(fullscreen blurred surfaces halve FPS on cross-GPU outputs)"
                    )
        if re.search(r"\bfullscreenSurface\s*:\s*true\b", text) and ns_match and ns_match.group(1) in blurred_ns:
            problems.append(f"{rel}: fullscreenSurface: true must use unblurred namespace 'quickshell-noblur'")
    svc = repo / "home/.config/systemd/user/quickshell.service"
    if svc.is_file() and "QSG_USE_SIMPLE_ANIMATION_DRIVER" in svc.read_text(encoding="utf-8"):
        problems.append("quickshell.service: QSG_USE_SIMPLE_ANIMATION_DRIVER breaks Qt vsync frame pacing")
    look = repo / "home/.config/hypr/hyprland/look.lua"
    if look.is_file():
        look_txt = look.read_text(encoding="utf-8")
        if not re.search(r"\bxray\s*=\s*true\b", look_txt):
            problems.append("look.lua: blur must keep xray = true (non-xray halves FPS on cross-GPU outputs)")
        if not re.search(r"quickshell-scrim", look_txt) or not re.search(r"\bdim_around\s*=\s*true\b", look_txt):
            problems.append("look.lua: missing dim_around = true layer rule for quickshell-scrim")
    return problems


def _type_has_prop(type_name: str, prop: str, type_files: dict[str, str], seen: set[str]) -> bool:
    if not type_name or type_name in seen or type_name not in type_files:
        return False
    seen.add(type_name)
    txt = type_files[type_name]
    if re.search(rf"^\s*(?:readonly\s+|required\s+)?property\s+\S+\s+{re.escape(prop)}\b", txt, re.M):
        return True
    base = re.search(r"^\s*([A-Z]\w*)\s*\{", txt, re.M)
    return _type_has_prop(base.group(1), prop, type_files, seen) if base else False


def _check_whichkey_sources(qml: dict[Path, str], shell_txt: str) -> list[str]:
    wk = re.search(r"\bWhichKey\s*\{", shell_txt)
    if not wk:
        return []
    wk_block = _brace_block(shell_txt, wk.end())
    req_props = sorted(set(re.findall(r"\bactiveSource\.(\w+)\b", wk_block)))
    if not req_props:
        return []
    source_ids: set[str] = set()
    if ps := re.search(r"\bpanelSources\s*:\s*\(\{([^}]*)\}\)", wk_block, re.S):
        source_ids.update(re.findall(r"\b\w+\s*:\s*(\w+)", ps.group(1)))
    source_ids.update(m.group(1) for m in re.finditer(r"\b(\w+)\.active\s*\?\s*\1\b", wk_block))
    id_to_type = {ident: typ for typ, ident in re.findall(r"\b([A-Z]\w*)\s*\{[^{}]*\bid\s*:\s*(\w+)\b", shell_txt)}
    type_files = {p.stem: txt for p, txt in qml.items()}
    problems: list[str] = []
    for src_id in sorted(source_ids):
        typ = id_to_type.get(src_id, "")
        for prop in req_props:
            if typ and not _type_has_prop(typ, prop, type_files, set()):
                problems.append(
                    f"shell.qml: WhichKey source '{src_id}' ({typ}.qml) lacks property '{prop}' "
                    f"read by activeSource.{prop}"
                )
    return problems


def check_lint(repo: Path) -> list[str]:
    qs = repo / "home/.config/quickshell"
    qml, js = load_qs(qs)
    problems = [p for f, txt in {**qml, **js}.items() for p in _check_file_hygiene(f, f.relative_to(qs).as_posix(), txt)]
    shell_txt = qml.get(qs / "shell.qml", "")
    if shell_txt and not re.search(r"^\s*settings\.watchFiles\s*:\s*false\b", shell_txt, re.M):
        problems.append("shell.qml: must set settings.watchFiles: false (in-process hot-reload destroys active WlSessionLock)")
    problems.extend(_check_surface_perf_guards(repo, qs, qml))
    problems.extend(_check_whichkey_sources(qml, shell_txt))
    qmllint = find_qmllint()
    if not qmllint:
        _require_tool(problems, "qmllint")
        return problems
    return problems + _run_qmllint(qs, qmllint)


def check_hygiene_files(repo: Path, rel_paths: list[str]) -> list[str]:
    qs = repo / "home/.config/quickshell"
    problems: list[str] = []
    for rel in rel_paths:
        path = (repo / rel).resolve()
        if not path.is_file() or not path.is_relative_to(qs):
            continue
        txt = strip_comments(path.read_text(encoding="utf-8"))
        problems.extend(_check_file_hygiene(path, path.relative_to(qs).as_posix(), txt))
    if any(Path(r).name in {"shell.qml", "Drawer.qml", "OverlayPanel.qml"} for r in rel_paths):
        qml, _ = load_qs(qs)
        problems.extend(_check_whichkey_sources(qml, qml.get(qs / "shell.qml", "")))
    return problems


# --- seam (Hyprland <-> Quickshell control plane) ----------------------------


def _brace_block(text: str, open_pos: int) -> str:
    depth, i = 1, open_pos
    while depth and i < len(text):
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        i += 1
    return text[open_pos:i]


def _qml_global_shortcuts(qml: dict[Path, str]) -> set[str]:
    names: set[str] = set()
    for text in qml.values():
        for m in re.finditer(r"\bVariants\s*\{", text):
            block = _brace_block(text, m.end())
            if "GlobalShortcut" in block and (mm := re.search(r"\bmodel:\s*\[([^\]]*)\]", block, re.S)):
                body = mm.group(1)
                obj_names = re.findall(r'\bname:\s*"([^"]+)"', body)
                names.update(obj_names if obj_names else re.findall(r'"([^"]+)"', body))
        for m in re.finditer(r"\bGlobalShortcut\s*\{", text):
            if nm := re.search(r'\bname:\s*"([^"]+)"', _brace_block(text, m.end())):
                names.add(nm.group(1))
    return names


def _check_global_shortcuts(repo: Path, qml: dict[Path, str]) -> tuple[list[str], int]:
    qml_sc = _qml_global_shortcuts(qml)
    binds_txt = (repo / "home/.config/hypr/hyprland/binds.lua").read_text(encoding="utf-8")
    lua_sc = set(re.findall(r'\bpanel\("([^"]+)"\)', binds_txt)) | set(re.findall(r'hl\.dsp\.global\("shell:([^"]+)"\)', binds_txt))
    problems = [f"binds.lua: GlobalShortcut 'shell:{n}' has no handler in quickshell" for n in sorted(lua_sc - qml_sc)]
    problems += [f"quickshell: GlobalShortcut 'shell:{n}' is never bound in binds.lua" for n in sorted(qml_sc - lua_sc)]
    return problems, len(lua_sc)


def _qml_bind_refs(qs: Path, qml: dict[Path, str]) -> list[tuple[str, str]]:
    refs: list[tuple[str, str]] = []
    for path, text in qml.items():
        rel = path.relative_to(qs).as_posix()
        refs.extend((rel, m.group(1)) for m in re.finditer(r'\b(?:bind:\s*|chordFor\(|desc\s*===\s*)"([^"]+: [^"]+)"', text))
        if path.name == "KeysPane.qml" and (am := re.search(r"actionIcons:\s*\(\{([^}]*)\}\)", text, re.S)):
            refs.extend((rel, key) for key in re.findall(r'"([^"]+: [^"]+)":', am.group(1)))
    return refs


def _check_bind_descriptions(repo: Path, qs: Path, qml: dict[Path, str]) -> list[str]:
    problems: list[str] = []
    if not shutil.which("lua"):
        _require_tool(problems, "lua")
        return problems
    with tempfile.TemporaryDirectory(prefix="seam-hypr-") as tmp:
        tmp_p = Path(tmp)
        (tmp_p / "run").mkdir(parents=True, exist_ok=True)
        (tmp_p / ".config/hypr").mkdir(parents=True, exist_ok=True)
        env = {**os.environ, "HOME": tmp, "XDG_CONFIG_HOME": str(tmp_p / ".config"), "XDG_RUNTIME_DIR": str(tmp_p / "run")}
        res = subprocess.run(["lua", str(repo / "tests/tools/hypr_check.lua"), str(repo), "--dump-binds"], capture_output=True, text=True, env=env)
        if res.returncode != 0:
            return [f"hypr_check.lua --dump-binds failed: {res.stderr.strip()}"]
        known = {line.strip() for line in res.stdout.splitlines() if line.strip()}
        return [f'{rel}: bind description "{desc}" is not registered by hyprland/binds.lua' for rel, desc in _qml_bind_refs(qs, qml) if desc not in known]


def _hypr_module_exports(repo: Path) -> dict[str, set[str]]:
    mods: dict[str, set[str]] = {}
    for lp in (repo / "home/.config/hypr/hyprland").glob("*.lua"):
        txt = lp.read_text(encoding="utf-8")
        exports = {a or b for a, b in re.findall(r"(?:function\s+M\.(\w+)|\bM\.(\w+)\s*=)", txt)}
        if ret := re.search(r"return\s*\{([^}]*)\}\s*$", txt):
            exports.update(re.findall(r"\b(\w+)\s*=", ret.group(1)))
        mods[lp.stem] = exports
    return mods


def _check_hypr_eval_refs(repo: Path, hypr_mods: dict[str, set[str]]) -> list[str]:
    problems: list[str] = []
    for path in repo_files(repo):
        rel = path.relative_to(repo).as_posix()
        if rel.startswith("tests/") or (txt := read_text(path)) is None:
            continue
        for mod, fn in re.findall(r'require\(\\?["\']hyprland\.(\w+)\\?["\']\)\.(\w+)', txt):
            if mod not in hypr_mods:
                problems.append(f"{rel}: require('hyprland.{mod}') does not exist")
            elif fn not in hypr_mods[mod]:
                problems.append(f"{rel}: hyprland.{mod}.{fn} is not exported")
        for alias, mod, tail in re.findall(r'local\s+(\w+)\s*=\s*require\(\\?["\']hyprland\.(\w+)\\?["\']\)([^\n]*)', txt):
            if mod not in hypr_mods:
                problems.append(f"{rel}: require('hyprland.{mod}') does not exist")
                continue
            problems.extend(f"{rel}: hyprland.{mod}.{fn} is not exported" for fn in re.findall(rf"\b{re.escape(alias)}\.(\w+)\(", tail) if fn not in hypr_mods[mod])
    return problems


def _check_hal_ipc(repo: Path, qs: Path, qml: dict[Path, str]) -> tuple[list[str], int]:
    hal_ipc_txt = qml.get(qs / "HalIpc.qml", "")
    ipc_handlers = {
        fn
        for m in re.finditer(r"\bIpcHandler\s*\{", hal_ipc_txt)
        if re.search(r'\btarget:\s*"hal"', (blk := _brace_block(hal_ipc_txt, m.end())))
        for fn in re.findall(r"^\s*function\s+(\w+)\s*\(", blk, re.M)
    }
    hal_pkg = repo / "home/.local/lib/hal"
    hal_sources = [repo / "home/.local/bin/hal"] + (sorted(hal_pkg.rglob("*.py")) if hal_pkg.is_dir() else [])
    hal_calls = {fn for src in hal_sources if src.is_file() for fn in re.findall(r'\bqs_hal\(\s*"([^"]+)"', read_text(src) or "")}
    problems = [f"hal: qs_hal('{fn}') has no matching handler in HalIpc.qml" for fn in sorted(hal_calls - ipc_handlers)]
    problems += [f"HalIpc.qml: IpcHandler function '{fn}' is never called via qs_hal()" for fn in sorted(ipc_handlers - hal_calls)]
    return problems, len(ipc_handlers)


def check_seam(repo: Path) -> list[str]:
    qs = repo / "home/.config/quickshell"
    qml, _ = load_qs(qs)
    gs_problems, n_shortcuts = _check_global_shortcuts(repo, qml)
    hypr_mods = _hypr_module_exports(repo)
    ipc_problems, n_ipc = _check_hal_ipc(repo, qs, qml)
    print(f"checked {n_shortcuts} GlobalShortcuts, {len(hypr_mods)} Hyprland Lua modules, and {n_ipc} HalIpc handlers")
    return gs_problems + _check_bind_descriptions(repo, qs, qml) + _check_hypr_eval_refs(repo, hypr_mods) + ipc_problems


CHECKS = {"lint": check_lint, "seam": check_seam}


def main() -> int:
    if len(sys.argv) >= 3 and sys.argv[1] == "hygiene":
        problems = check_hygiene_files(Path(sys.argv[2]).resolve(), sys.argv[3:])
        if problems:
            sys.exit("\n".join(sorted(set(problems))))
        return 0
    if len(sys.argv) != 3 or sys.argv[1] not in CHECKS:
        sys.exit("usage: qml_check.py <lint|seam|hygiene> REPO [FILES...]")
    if problems := CHECKS[sys.argv[1]](Path(sys.argv[2]).resolve()):
        sys.exit("\n".join(sorted(set(problems))))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
