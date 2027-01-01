#!/usr/bin/env bats
# Every file parses with the program that will read it.

load helpers

shebang_files() {
    local f first
    repo_files | while IFS= read -r f; do
        IFS= read -r first <"$REPO/$f" || true
        if [[ "$first" =~ ^#!.*[/\ ]($1)($|\ ) ]]; then
            printf '%s\n' "$f"
        fi
    done
    return 0
}

# check_each CMD... : run CMD FILE for every file on stdin, report all failures.
check_each() {
    local f out bad=0
    while IFS= read -r f; do
        if ! out="$("$@" "$REPO/$f" 2>&1)"; then
            printf '%s\n%s\n' "FAILED: $f" "$out" >&2
            bad=1
        fi
    done
    return "$bad"
}

@test "scripts in .local/bin and .local/libexec/hal are executable and have a shebang" {
    local f first bad=0
    while IFS= read -r f; do
        IFS= read -r first <"$REPO/$f" || true
        [[ -x "$REPO/$f" ]] || { echo "not executable: $f" >&2; bad=1; }
        [[ "$first" == '#!'* ]] || { echo "no shebang: $f" >&2; bad=1; }
    done < <(repo_files 'home/.local/bin/*' 'home/.local/libexec/hal/*' install.sh uninstall.sh)
    [[ "$bad" -eq 0 ]]
}

@test "bash and sh scripts parse" {
    { shebang_files 'bash'; repo_files '*.sh' '*.bash'; } | grep -v '^etc/' | sort -u | check_each bash -n
    { shebang_files 'sh'; echo 'etc/profile.d/zz-hyprland-tty1.sh'; } | sort -u | check_each sh -n
}

@test "shellcheck finds no style issues" {
    need shellcheck
    cd "$REPO"
    local files
    mapfile -t files < <({ shebang_files 'bash|sh'; repo_files '*.sh'; } | sort -u)
    run shellcheck -S style -x -e SC1090,SC1091 "${files[@]}"
    assert_status 0
}

@test "executable bash scripts use set -euo pipefail and safe trap variables" {
    cd "$REPO"
    local files
    mapfile -t files < <(shebang_files 'bash' | sort -u)
    run python3 - "${files[@]}" <<'EOF'
import re, sys
from pathlib import Path

problems = []
TRAP_RE = re.compile(r"""^\s*trap\s+'([^']*)'\s+(.*)$""")
VAR_RE = re.compile(r"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)(?::[-?+=][^}]*)?\}|([A-Za-z_][A-Za-z0-9_]*))")
FUNC_RE = re.compile(r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(\)\s*\{")
LOCAL_RE = re.compile(r"^\s*local\b(?:\s+-[A-Za-z]+)*\s+(.+)$")

for rel in sys.argv[1:]:
    txt = Path(rel).read_text(encoding="utf-8")
    if not re.search(r"^set -euo pipefail\b", txt, re.M):
        problems.append(f"{rel}: missing 'set -euo pipefail'")
    in_func, depth = False, 0
    func_locals: set[str] = set()
    assigned_globals: set[str] = set()
    for lineno, line in enumerate(txt.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith("#"):
            continue
        if not in_func and FUNC_RE.match(line):
            in_func, depth, func_locals = True, line.count("{") - line.count("}"), set()
            continue
        if in_func:
            depth += line.count("{") - line.count("}")
            if m := LOCAL_RE.match(line):
                for tok in re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)(?:=|$|\s)", m.group(1)):
                    func_locals.add(tok)
        elif m := re.match(r"^\s*([A-Za-z_][A-Za-z0-9_]*)=", line):
            assigned_globals.add(m.group(1))
        if tm := TRAP_RE.match(line):
            body, sigs = tm.groups()
            if not re.search(r"\b(EXIT|HUP|INT|TERM)\b", sigs):
                continue
            guarded = {m.group(1) for m in re.finditer(r"\$\{([A-Za-z_][A-Za-z0-9_]*):-", body)}
            for m in VAR_RE.finditer(body):
                var = m.group(1) or m.group(2)
                if in_func and var in func_locals:
                    problems.append(f"{rel}:{lineno}: trap references local variable '${var}' (unbound under set -u at EXIT)")
                elif var not in guarded and var not in assigned_globals:
                    problems.append(f"{rel}:{lineno}: trap references unguarded variable '${var}' (use '${{{var}:-}}' or assign globally first)")
        if in_func and depth <= 0:
            in_func, depth, func_locals = False, 0, set()

if problems:
    sys.exit("\n".join(problems))
EOF
    assert_status 0
}

@test "python files compile and pass strict ruff and ty" {
    local files
    mapfile -t files < <({ shebang_files 'python3?'; repo_files '*.py'; } | grep -v '^tests/tools/stubs/' | sort -u)
    cd "$REPO"
    run python3 -c 'import sys; [compile(open(f, encoding="utf-8").read(), f, "exec") for f in sys.argv[1:]]' "${files[@]}"
    assert_status 0
    command -v ruff >/dev/null || skip_or_fail "lint part needs ruff"
    run ruff check --no-cache --quiet --config "$REPO/pyproject.toml" "${files[@]}"
    assert_status 0
    local -a ty_cmd=()
    if command -v ty >/dev/null; then
        ty_cmd=(ty)
    elif command -v uvx >/dev/null; then
        ty_cmd=(uvx --offline ty)
    else
        skip_or_fail "typecheck part needs ty or uvx"
    fi
    run "${ty_cmd[@]}" check --output-format concise --error-on-warning "${files[@]}"
    assert_status 0
}

@test "lua files parse" {
    need luac
    # Templates hold placeholders; what apply-ui renders from them is checked.
    repo_files '*.lua' '*.lua.example' | grep -v '/ui/templates/' | check_each luac -p
}

@test "hyprland lua has no lua-language-server warnings" {
    need lua-language-server
    cd "$REPO"
    run lua-language-server --check=home/.config/hypr --checklevel=Warning \
        --configpath=home/.config/hypr/.luarc.json \
        --logpath="$BATS_TEST_TMPDIR/lls-log" --metapath="$BATS_TEST_TMPDIR/lls-meta"
    local problems
    problems="$(sed -E 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\r/\n/g' <<<"$output" | grep -E '^home/.*\[(Warning|Error)\]' || true)"
    [[ -z "$problems" ]] || fail "$problems"
}

@test "json files parse" {
    local files
    mapfile -t files < <(repo_files '*.json' '*.json.example')
    cd "$REPO"
    run python3 -c 'import json, sys; [json.load(open(f, encoding="utf-8")) for f in sys.argv[1:]]' "${files[@]}"
    assert_status 0
}

@test "toml files parse" {
    local files
    mapfile -t files < <(repo_files '*.toml')
    cd "$REPO"
    run python3 -c 'import sys, tomllib; [tomllib.load(open(f, "rb")) for f in sys.argv[1:]]' "${files[@]}"
    assert_status 0
}

@test "javascript files parse and pass tsc --checkJs" {
    need node
    # QML's ".pragma library" line is not JavaScript; blank it out for the syntax check.
    local f bad=0
    while IFS= read -r f; do
        sed 's/^\.pragma .*$//' "$REPO/$f" >"$BATS_TEST_TMPDIR/check.js"
        node --check "$BATS_TEST_TMPDIR/check.js" || { echo "FAILED: $f" >&2; bad=1; }
    done < <(repo_files '*.js')
    [[ "$bad" -eq 0 ]]

    command -v tsc >/dev/null || skip_or_fail "typecheck part needs tsc"
    local qs_dir="$BATS_TEST_TMPDIR/qs-tsc"
    mkdir -p "$qs_dir"
    cp "$REPO/home/.config/quickshell/jsconfig.json" "$qs_dir/jsconfig.json"
    for f in "$REPO/home/.config/quickshell/"*.js; do
        sed 's/^\.pragma .*$/\/\/ &/' "$f" >"$qs_dir/$(basename "$f")"
    done
    run tsc -p "$qs_dir/jsconfig.json"
    assert_status 0
}

@test "qml files pass qmllint typecheck and hygiene checks" {
    run python3 "$BATS_TEST_DIRNAME/tools/qml_check.py" lint "$REPO"
    assert_status 0
}

hypr_lua_verify() {
    need lua
    export HOME="$BATS_TEST_TMPDIR/hypr-lua-home"
    export XDG_CONFIG_HOME="$HOME/.config"
    mkdir -p "$HOME/.config/hypr" "$HOME/.config/apps"
    cp -r "$REPO/home/.config/ui" "$HOME/.config/ui"
    python3 "$REPO/home/.local/libexec/hal/apply-ui" --no-reload >/dev/null
    cp "$REPO/home/.config/apps/catalog.toml" "$HOME/.config/apps/catalog.toml"
    # Render apps.lua from catalog.toml so binds.lua also checks special-workspace key collisions.
    python3 -c '
import importlib.machinery, importlib.util, tomllib
from pathlib import Path
p = Path("'"$REPO"'/home/.local/libexec/hal/apply-apps")
loader = importlib.machinery.SourceFileLoader("apply_apps", str(p))
spec = importlib.util.spec_from_loader("apply_apps", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
cat = tomllib.loads(Path("'"$HOME/.config/apps/catalog.toml"'").read_text())
specials = [mod.special(c, c["apps"][0], c["key"]) for c in cat["category"]]
mod.render(cat, {"browser": cat["browsers"][0]["id"], "special": specials})
'
    rm -f "$HOME/.config/hypr/local.lua"
    [[ -z "${1:-}" ]] || cp "$1" "$HOME/.config/hypr/local.lua"
    mkdir -p "$BATS_TEST_TMPDIR/run"
    run env XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run" lua "$BATS_TEST_DIRNAME/tools/hypr_check.lua" "$REPO" --load-only
    assert_status 0
}

@test "hyprland.lua loads cleanly without local.lua (no duplicate binds or shadowed rules)" {
    hypr_lua_verify
}

@test "hyprland.lua loads cleanly with local.lua.example" {
    hypr_lua_verify "$REPO/home/.config/hypr/local.lua.example"
}

@test "hyprland.lua survives a broken local.lua" {
    echo 'this is not lua {' >"$BATS_TEST_TMPDIR/broken.lua"
    hypr_lua_verify "$BATS_TEST_TMPDIR/broken.lua"
}

# hyprland_verify [LOCAL]: Hyprland itself loads hyprland.lua, with LOCAL as
# local.lua (none: a fresh checkout has no machine-local overrides).
hyprland_verify() {
    need Hyprland
    export HOME="$BATS_TEST_TMPDIR/hypr-home"
    export XDG_CONFIG_HOME="$HOME/.config"
    export XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run"
    mkdir -p "$HOME/.config" "$HOME/.local" "$XDG_RUNTIME_DIR"
    cp -r "$REPO/home/.config/hypr" "$HOME/.config/hypr"
    cp -r "$REPO/home/.config/ui" "$HOME/.config/ui"
    python3 "$REPO/home/.local/libexec/hal/apply-ui" --no-reload >/dev/null
    cp -r "$REPO/home/.local/bin" "$HOME/.local/bin"
    cp -r "$REPO/home/.local/libexec" "$HOME/.local/libexec"
    rm -f "$HOME/.config/hypr/local.lua"
    [[ -z "${1:-}" ]] || cp "$1" "$HOME/.config/hypr/local.lua"
    # Hyprland 0.57.2's --verify-config segfaults tearing down any hl.timer (and leaves a
    # coredump per run), so load the real config through a copy of hl with timers stubbed.
    cat >"$HOME/.config/hypr/verify.lua" <<'LUA'
local timer = { set_enabled = function() end, set_timeout = function() end }
hl.timer = function() return timer end
dofile(os.getenv("HOME") .. "/.config/hypr/hyprland.lua")
LUA
    run timeout 30 Hyprland --verify-config --config "$HOME/.config/hypr/verify.lua"
    ((status < 128)) || fail "Hyprland --verify-config crashed ($status): $output"
    [[ "$output" == *"config ok"* ]] || fail "$output"
}

@test "hyprland accepts the config without machine-local overrides" {
    hyprland_verify
}

@test "hyprland accepts the config with the example local.lua" {
    hyprland_verify "$REPO/home/.config/hypr/local.lua.example"
}

@test "hyprland config survives a broken local.lua" {
    echo 'this is not lua {' >"$BATS_TEST_TMPDIR/broken.lua"
    hyprland_verify "$BATS_TEST_TMPDIR/broken.lua"
}

@test "ghostty accepts arch.conf" {
    need ghostty
    # The main config, in .files, includes it.
    export HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME/.config/ghostty"
    cp -r "$REPO/home/.config/ghostty/." "$HOME/.config/ghostty/"
    run ghostty +validate-config --config-file="$HOME/.config/ghostty/arch.conf"
    assert_status 0
}

@test "compiled quickshell shader matches its source" {
    local qsb=/usr/lib/qt6/bin/qsb
    [[ -x "$qsb" ]] || skip_or_fail "needs Qt6 qsb"
    local dir="$REPO/home/.config/quickshell/shaders" src name
    for src in "$dir"/*.frag; do
        name="${src##*/}"
        "$qsb" --qt6 -o "$BATS_TEST_TMPDIR/$name.qsb" "$src"
        cmp "$BATS_TEST_TMPDIR/$name.qsb" "$src.qsb" ||
            fail "$name.qsb is stale: rebuild it with qsb --qt6 -o $name.qsb $name"
    done
}

@test "emoji table has the shape the launcher reads" {
    python3 - "$REPO/home/.config/quickshell/emojis.json" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert isinstance(data, list) and len(data) > 100, "expected a long list"
groups = {"smileys", "people", "animals", "food", "travel", "activities", "objects", "symbols", "flags"}
bad = [e for e in data if not (isinstance(e, dict) and e.get("e") and isinstance(e.get("k"), str) and e.get("g") in groups)]
assert not bad, f"entries without valid e/k/g: {bad[:3]}"
seen, dups = set(), set()
for e in data:
    (dups if e["e"] in seen else seen).add(e["e"])
assert not dups, f"duplicate emoji: {sorted(dups)[:10]}"
EOF
}
