#!/usr/bin/env python3
"""Unified static checker for Quickshell QML/JS, Hyprland↔Quickshell seam, catalog/apps, and dead code.

Usage: qml_check.py <lint|refs|seam|dead|apps> REPO
"""

import collections
import importlib.machinery
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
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

SINGLETON_RE = re.compile(r"^\s*pragma\s+Singleton\b", re.M)
MEMBER_RE = re.compile(
    r"^(?:\t|    )(?:default\s+|required\s+|readonly\s+)*"
    r"(?:property\s+(?:[\w.]+(?:<[^>]*>)?)\s+(\w+)|function\s+(\w+)|signal\s+(\w+))"
)
ANY_MEMBER_RE = re.compile(
    r"^\s*(?:default\s+|required\s+|readonly\s+)*"
    r"(?:property\s+(?:[\w.]+(?:<[^>]*>)?)\s+(\w+)|function\s+(\w+)|signal\s+(\w+))",
    re.M,
)
LINE_ICON_RE = re.compile(r'^\s*"([a-z0-9-]+)":\s*\'')
QMLLINT_LINE_RE = re.compile(r"^(?:Error|Warning|Info):\s+([^:]+):(\d+):(\d+):\s+(.*?)\s+\[([^\]]+)\]$")
TYPED_PROP_RE = re.compile(r"^\s*(?:readonly\s+)?property\s+(?:int|real|double|bool|string)\s+\w+\s*:\s*(.+)$")
BUILTIN = {"objectName", "destroy", "toString", "connect", "disconnect"}
STANDALONE_BINS = {"prime-run", "hal"}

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
        # Runtime null/undefined safety guards (patterns that silently pass qmllint).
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


def line_icons(qs: Path) -> list[tuple[int, str]]:
    return [
        (lineno, m.group(1))
        for lineno, line in enumerate((qs / "widgets/LineIcons.js").read_text(encoding="utf-8").splitlines(), 1)
        if (m := LINE_ICON_RE.match(line))
    ]


def _require_tool(problems: list[str], tool: str) -> None:
    if os.environ.get("HAL_REQUIRE_ALL_TOOLS") == "1":
        problems.append(f"{tool} not found (required by HAL_REQUIRE_ALL_TOOLS=1)")


def _has_external_ref(counts: collections.Counter, per_file: dict[Path, set], path: Path, sym: object) -> bool:
    return counts[sym] > (1 if sym in per_file.get(path, ()) else 0)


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


def check_lint(repo: Path) -> list[str]:
    qs = repo / "home/.config/quickshell"
    qml, js = load_qs(qs)
    problems = [p for f, txt in {**qml, **js}.items() for p in _check_file_hygiene(f, f.relative_to(qs).as_posix(), txt)]
    shell_txt = qml.get(qs / "shell.qml", "")
    if shell_txt and not re.search(r"^\s*settings\.watchFiles\s*:\s*false\b", shell_txt, re.M):
        problems.append("shell.qml: must set settings.watchFiles: false (in-process hot-reload destroys active WlSessionLock)")
    qmllint = find_qmllint()
    if not qmllint:
        _require_tool(problems, "qmllint")
        return problems
    return problems + _run_qmllint(qs, qmllint)


# --- refs --------------------------------------------------------------------


def _collect_owners(qml: dict[Path, str], js: dict[Path, str]) -> dict[str, tuple[Path, set[str]]]:
    owners: dict[str, tuple[Path, set[str]]] = {}
    for path, text in qml.items():
        if SINGLETON_RE.search(text):
            names: set[str] = set()
            for groups in ANY_MEMBER_RE.findall(text):
                name = next(g for g in groups if g)
                names.update({name, f"{name}Changed", f"on{name[0].upper()}{name[1:]}Changed"})
            owners[path.stem] = (path, names)
    for path, text in qml.items():
        for file_name, alias in re.findall(r'^\s*import\s+"([^"]+\.js)"\s+as\s+(\w+)', text, re.M):
            module = (path.parent / file_name).resolve()
            if module in js:
                owners[alias] = (module, set(re.findall(r"^(?:function|var)\s+(\w+)", js[module], re.M)))
    return owners


def _check_member_refs(qs: Path, qs_all: dict[Path, str], owners: dict[str, tuple[Path, set[str]]]) -> list[str]:
    problems, checked = [], 0
    for path, text in qs_all.items():
        for lineno, line in enumerate(text.splitlines(), 1):
            if re.match(r"\s*import\b", line):
                continue
            for owner, member in re.findall(r"(?<![\w.\"'])([A-Z]\w*)\.([A-Za-z_]\w*)", line):
                if owner not in owners or owners[owner][0] == path:
                    continue
                checked += 1
                if member not in owners[owner][1] and member not in BUILTIN:
                    problems.append(f"{path.relative_to(qs)}:{lineno}: {owner}.{member} is not defined in {owners[owner][0].relative_to(qs)}")
    print(f"checked {checked} member uses of {', '.join(sorted(owners))}")
    if checked == 0:
        problems.append("found nothing to check: the scan is broken")
    return problems


def _check_icon_refs(qs: Path, qml: dict[Path, str]) -> list[str]:
    known = {name for _, name in line_icons(qs)}
    problems, icon_checked = [], 0
    for path, text in qml.items():
        named = re.findall(r"\b(?:icon|lineIcon|offIcon)\s*:\s*([^\n,]+)", text)
        named += re.findall(r"\bLineIcon\s*\{[^{}]*?\bname\s*:\s*([^\n,]+)", text)
        for expression in named:
            for name in re.findall(r'(?<![=!]=\s)"([a-z][a-z0-9-]*)"', expression):
                icon_checked += 1
                if name not in known:
                    problems.append(f'{path.relative_to(qs)}: no line icon "{name}" in widgets/LineIcons.js')
    print(f"checked {icon_checked} icon names")
    if icon_checked == 0:
        problems.append("found no icon names: the scan is broken")
    return problems


def check_refs(repo: Path) -> list[str]:
    qs = repo / "home/.config/quickshell"
    qml, js = load_qs(qs)
    return _check_member_refs(qs, {**qml, **js}, _collect_owners(qml, js)) + _check_icon_refs(qs, qml)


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


# --- dead --------------------------------------------------------------------


def _singleton_member_lines(text: str) -> list[tuple[int, str, str]]:
    found, in_conn, depth = [], False, 0
    for lineno, line in enumerate(text.splitlines(), 1):
        if re.search(r"\bConnections\s*\{", line):
            in_conn, depth = True, line.count("{") - line.count("}")
            continue
        if in_conn:
            depth += line.count("{") - line.count("}")
            if depth <= 0:
                in_conn = False
            continue
        if m := MEMBER_RE.match(line):
            member = next(g for g in m.groups() if g)
            if not member.startswith(("_", "on")):
                found.append((lineno, line, member))
    return found


def _check_dead_qs(repo: Path, qml: dict[Path, str], js: dict[Path, str]) -> list[str]:
    qs_all = {**qml, **js}
    qs_words = {p: set(re.findall(r"\b\w+\b", t)) for p, t in qs_all.items()}
    qs_word_counts = collections.Counter(w for ws in qs_words.values() for w in ws)
    qs_dot_refs = {p: set(re.findall(r"\b([A-Z]\w*)\.(\w+)\b", t)) for p, t in qs_all.items()}
    qs_dot_counts = collections.Counter(ref for refs in qs_dot_refs.values() for ref in refs)
    problems = [f"{p.relative_to(repo)}: unused QML component '{p.stem}'" for p in qml if p.stem != "shell" and not _has_external_ref(qs_word_counts, qs_words, p, p.stem)]
    problems += [f"{p.relative_to(repo)}: unused JS module '{p.name}'" for p in js if not any(p.name in t for op, t in qs_all.items() if op != p)]
    for p, txt in qml.items():
        if not SINGLETON_RE.search(txt):
            continue
        sname, rel = p.stem, p.relative_to(repo).as_posix()
        local_counts = collections.Counter(re.findall(r"\b\w+\b", txt))
        for lineno, line, member in _singleton_member_lines(txt):
            cap = member[0].upper() + member[1:]
            ext_used = _has_external_ref(qs_dot_counts, qs_dot_refs, p, (sname, member)) or any(
                _has_external_ref(qs_word_counts, qs_words, p, tok) for tok in (f"on{cap}", f"on{cap}Changed", f"{member}Changed")
            )
            if not ext_used and local_counts[member] <= len(re.findall(rf"\b{re.escape(member)}\b", line)):
                problems.append(f"{rel}:{lineno}: unused singleton member '{sname}.{member}'")
    return problems


def _check_dead_icons(repo: Path, qs: Path, qs_all: dict[Path, str]) -> list[str]:
    icons_js = qs / "widgets/LineIcons.js"
    corpus = "\n".join(t for p, t in qs_all.items() if p != icons_js) + "\n" + (read_text(repo / "home/.config/apps/catalog.toml") or "") + "\n" + (read_text(repo / "home/.local/libexec/hal/apply-apps") or "")
    problems = [f"{icons_js.relative_to(repo)}:{lineno}: unused line icon '{name}'" for lineno, name in line_icons(qs) if f'"{name}"' not in corpus and f"'{name}'" not in corpus]
    if (qs / "icons").is_dir():
        problems += [f"{ic.relative_to(repo)}: unused icon file" for ic in sorted((qs / "icons").iterdir()) if ic.is_file() and ic.name not in corpus]
    return problems


def _check_dead_lib_file(repo: Path, lf: Path, word_counts: collections.Counter, per_file_words: dict[Path, set[str]], var_counts: collections.Counter) -> list[str]:
    problems, txt, rel, seen_vars = [], lf.read_text(encoding="utf-8"), lf.relative_to(repo).as_posix(), set()
    local_counts = collections.Counter(re.findall(r"\b\w+\b", txt))
    for lineno, line in enumerate(txt.splitlines(), 1):
        if m_fn := re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*\(\)\s*\{", line):
            fn = m_fn.group(1)
            if not _has_external_ref(word_counts, per_file_words, lf, fn) and local_counts[fn] <= 1:
                problems.append(f"{rel}:{lineno}: unused library function '{fn}'")
        if (m_var := re.match(r"^\s*(_C_[A-Z0-9_]+)=", line)) and m_var.group(1) not in seen_vars:
            seen_vars.add(var := m_var.group(1))
            if var_counts[var] == 0:
                problems.append(f"{rel}:{lineno}: unused library variable '{var}'")
    return problems


def _check_dead_scripts_and_libs(repo: Path, non_test: dict[Path, str]) -> list[str]:
    problems: list[str] = []
    for script_dir in (repo / "home/.local/bin", repo / "home/.local/libexec/hal"):
        if not script_dir.is_dir():
            continue
        for bf in sorted(script_dir.iterdir()):
            if bf.is_file() and bf.name not in STANDALONE_BINS:
                pat = re.compile(rf"(?<![\w-]){re.escape(bf.name)}(?![\w-])")
                if not any(pat.search(t) for op, t in non_test.items() if op != bf):
                    problems.append(f"{bf.relative_to(repo)}: unreferenced script")
    words = {op: set(re.findall(r"\b\w+\b", t)) for op, t in non_test.items()}
    word_counts = collections.Counter(w for ws in words.values() for w in ws)
    var_counts = collections.Counter(v for t in non_test.values() for v in set(re.findall(r"\$\{?(_C_[A-Z0-9_]+)\b", t)))
    for lf in sorted((repo / "home/.local/lib/dotfiles").glob("*.sh")):
        problems.extend(_check_dead_lib_file(repo, lf, word_counts, words, var_counts))
    return problems


def _check_dead_ui_vars(repo: Path, non_test: dict[Path, str]) -> list[str]:
    ui_sh_tpl = repo / "home/.config/ui/templates/ui.sh"
    if not ui_sh_tpl.is_file():
        return []
    other = "\n".join(ot for op, ot in non_test.items() if op not in (ui_sh_tpl, repo / "home/.config/ui/ui.sh"))
    return [
        f"{ui_sh_tpl.relative_to(repo)}:{lineno}: unused template variable '{m.group(1)}'"
        for lineno, line in enumerate(ui_sh_tpl.read_text(encoding="utf-8").splitlines(), 1)
        if (m := re.match(r"^(UI_[A-Z0-9_]+)=", line)) and m.group(1) not in other
    ]


def check_dead(repo: Path) -> list[str]:
    qs = repo / "home/.config/quickshell"
    non_test = {p: txt for p in repo_files(repo) if not p.relative_to(repo).as_posix().startswith("tests/") and (txt := read_text(p)) is not None}
    qml, js = load_qs(qs)
    return _check_dead_qs(repo, qml, js) + _check_dead_icons(repo, qs, {**qml, **js}) + _check_dead_scripts_and_libs(repo, non_test) + _check_dead_ui_vars(repo, non_test)


# --- apps --------------------------------------------------------------------


def _check_category_apps(qs: Path, where: str, category: dict, known_icons: set[str]) -> list[str]:
    problems = [f"{where}: {ic} is not in LineIcons.js" for ic in [category.get("icon", "")] + [a.get("icon", "") for a in category["apps"]] if ic and ic not in known_icons]
    for a in category["apps"]:
        if len([k for k in ("term", "exec") if k in a]) != 1:
            problems.append(f"{where}: {a['name']} needs one of term, exec")
        if "exec" in a and "class" not in a:
            problems.append(f"{where}: {a['name']} runs a program but names no window class")
        if a.get("app_icon", "").startswith("icons/") and not (qs / a["app_icon"]).is_file():
            problems.append(f"{where}: {a['app_icon']} is not in the repo")
    return problems


def _check_catalog_categories(qs: Path, catalog: dict, known_icons: set[str]) -> list[str]:
    problems, reserved, ids, keys = [], set(catalog["reserved"]), set(), {}
    for c in catalog["category"]:
        where, key = f"category {c['id']}", c.get("key", "")
        if c["id"] in ids:
            problems.append(f"{where}: twice")
        ids.add(c["id"])
        if not re.fullmatch(r"[A-Z]", key) or key in reserved:
            problems.append(f"{where}: key {key!r} is not a free letter")
        elif key in keys:
            problems.append(f"{where}: key {key} is {keys[key]}'s too")
        keys[key] = c["id"]
        problems.extend(_check_category_apps(qs, where, c, known_icons))
    return problems


def _check_catalog_render(repo: Path, catalog: dict) -> list[str]:
    problems, luac, old_xdg = [], shutil.which("luac"), os.environ.get("XDG_CONFIG_HOME")
    if not luac:
        _require_tool(problems, "luac")
    with tempfile.TemporaryDirectory(prefix="apps-check-") as tmp:
        os.environ["XDG_CONFIG_HOME"] = tmp
        try:
            loader = importlib.machinery.SourceFileLoader("apply_apps", str(repo / "home/.local/libexec/hal/apply-apps"))
            spec = importlib.util.spec_from_loader("apply_apps", loader)
            assert spec is not None
            apps = importlib.util.module_from_spec(spec)
            loader.exec_module(apps)
            specials = [{**apps.special(c, a, c["key"]), "name": f"{c['id']}-{i}"} for c in catalog["category"] for i, a in enumerate(c["apps"])]
            for b in catalog["browsers"]:
                apps.render(catalog, {"browser": b["id"], "special": specials})
                if luac and (run := subprocess.run([luac, "-p", str(Path(tmp) / "apps/apps.lua")], capture_output=True, text=True)).returncode:
                    problems.append(f"apps.lua for {b['id']}: {run.stderr.strip()}")
                if len(json.loads((Path(tmp) / "apps/apps.json").read_text())["specials"]) != len(specials):
                    problems.append(f"apps.json for {b['id']}: specials missing")
        finally:
            os.environ.pop("XDG_CONFIG_HOME", None) if old_xdg is None else os.environ.__setitem__("XDG_CONFIG_HOME", old_xdg)
    return problems


def check_apps(repo: Path) -> list[str]:
    qs = repo / "home/.config/quickshell"
    with open(repo / "home/.config/apps/catalog.toml", "rb") as f:
        catalog = tomllib.load(f)
    problems = [f"browser {b['id']}: no package" for b in catalog["browsers"] if not any(b.get(s) for s in ("pacman", "flatpak", "pkgbuild"))]
    for item in catalog["browsers"] + [a for c in catalog["category"] for a in c["apps"]]:
        for name in item.get("pkgbuild", []):
            if not (repo / "home/.local/share/pkgbuilds" / name / "PKGBUILD").is_file():
                problems.append(f"{item.get('id', item.get('name'))}: no PKGBUILD for {name}")
    return problems + _check_catalog_categories(qs, catalog, {name for _, name in line_icons(qs)}) + _check_catalog_render(repo, catalog)


CHECKS = {"lint": check_lint, "refs": check_refs, "seam": check_seam, "dead": check_dead, "apps": check_apps}


def main() -> int:
    if len(sys.argv) != 3 or sys.argv[1] not in CHECKS:
        sys.exit("usage: qml_check.py <lint|refs|seam|dead|apps> REPO")
    if problems := CHECKS[sys.argv[1]](Path(sys.argv[2]).resolve()):
        sys.exit("\n".join(sorted(set(problems))))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
