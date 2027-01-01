#!/usr/bin/env bats
# The pieces of the repo agree with each other: callers and handlers, units and
# scripts, stow packages and ignore rules, package lists and the tools used.

load helpers

QS="home/.config/quickshell"
UNITS="home/.config/systemd/user"

# --- quickshell --------------------------------------------------------------

@test "hyprland and quickshell control seam agrees (GlobalShortcut, bind IDs, Lua eval)" {
    run python3 "$BATS_TEST_DIRNAME/tools/qml_check.py" seam "$REPO"
    assert_status 0
}

@test "qml files referenced by name exist" {
    # Loader/Component sources and shader paths given as strings.
    local bad=0 ref file dir
    while IFS=: read -r file ref; do
        dir="$(dirname "$REPO/$file")"
        [[ -e "$dir/$ref" || -e "$REPO/$QS/$ref" ]] || { echo "$file: missing $ref" >&2; bad=1; }
    done < <(cd "$REPO" && grep -oE '"[A-Za-z0-9_.][A-Za-z0-9_./-]*\.(qml|qsb|frag|json|js)"' -r "$QS" --include='*.qml' | tr -d '"' | sort -u)
    [[ "$bad" -eq 0 ]]
}

@test "every quickshell views/*.qml is registered in qml_view_oracle.qml" {
    run python3 - "$REPO" <<'EOF'
import re, sys
from pathlib import Path
repo = Path(sys.argv[1])
qs = repo / "home/.config/quickshell"
views = sorted(p.relative_to(qs).as_posix() for p in (qs / "views").rglob("*.qml"))
oracle = (repo / "tests/tools/qml_view_oracle.qml").read_text(encoding="utf-8")
registered = sorted(set(re.findall(r'path:\s*"(views/[^"]+\.qml)"', oracle)))
missing = sorted(set(views) - set(registered))
extra = sorted(set(registered) - set(views))
assert not missing and not extra, f"missing={missing} extra={extra}"
EOF
    assert_status 0
}

# --- script references -------------------------------------------------------

@test "every referenced ~/.local/bin and ~/.local/libexec/hal script exists and is executable" {
    local bad=0 file name
    while IFS=: read -r file name; do
        # ghostty-effects is linked from .files; bedtime and mesa-egl are FreshArchLinux's.
        if [[ ! -x "$REPO/home/.local/bin/$name" && "$name" != ghostty-effects && "$name" != bedtime && "$name" != mesa-egl ]]; then
            echo "$file refers to .local/bin/$name, which does not exist" >&2
            bad=1
        fi
    done < <(
        cd "$REPO" && repo_files | grep -v '^tests/' | tr '\n' '\0' |
            xargs -0 grep -IoE '\.local/bin/[A-Za-z0-9_-]+' 2>/dev/null |
            sed -E 's|:\.local/bin/|:|' | sort -u
    )
    while IFS=: read -r file name; do
        if [[ ! -x "$REPO/home/.local/libexec/hal/$name" ]]; then
            echo "$file refers to .local/libexec/hal/$name, which does not exist" >&2
            bad=1
        fi
    done < <(
        cd "$REPO" && repo_files | grep -v '^tests/' | tr '\n' '\0' |
            xargs -0 grep -IoE '\.local/libexec/hal/[A-Za-z0-9_-]+' 2>/dev/null |
            sed -E 's|:\.local/libexec/hal/|:|' | sort -u
    )
    [[ "$bad" -eq 0 ]]
}

@test "hal bash dispatcher fast-path commands match help.LIBEXEC_PASSTHROUGH and libexec/hal" {
    run python3 -B - "$REPO" <<'EOF'
import re, sys
from pathlib import Path
repo = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(repo / "home/.local/lib"))
from hal.help import LIBEXEC_PASSTHROUGH

dispatcher = (repo / "home/.local/bin/hal").read_text(encoding="utf-8")
# Extract every fast-path case label inside the dispatcher's case block.
body = dispatcher.split('case "${1:-}" in', 1)[1].split("esac", 1)[0]
fast_cmds = set()
for m in re.finditer(r"^\s*([a-z0-9_| -]+)\)\s*$", body, re.M):
    for tok in m.group(1).split("|"):
        tok = tok.strip()
        if tok:
            fast_cmds.add(tok)

expected = set()
for cmd, (script, _desc, aliases) in LIBEXEC_PASSTHROUGH.items():
    expected.add(cmd)
    expected.update(aliases)
    target = repo / "home/.local/libexec/hal" / script
    assert target.is_file() and (target.stat().st_mode & 0o111), f"missing executable {target}"

assert fast_cmds == expected, f"dispatcher {sorted(fast_cmds)} != registry {sorted(expected)}"
EOF
    assert_status 0
}

@test "sourced shell libraries exist" {
    local bad=0 file name
    while IFS=: read -r file name; do
        [[ -f "$REPO/home/.local/lib/$name" ]] ||
            { echo "$file sources missing .local/lib/$name" >&2; bad=1; }
    done < <(cd "$REPO" && grep -IoE '\.local/lib/[A-Za-z0-9_./-]+' -r home install.sh uninstall.sh | sed -E 's|:\.local/lib/|:|' | sort -u)
    [[ "$bad" -eq 0 ]]
}

# --- systemd -----------------------------------------------------------------

@test "every timer has its service, and can be enabled" {
    local timer
    for timer in "$REPO/$UNITS"/*.timer; do
        [[ -f "${timer%.timer}.service" ]] || fail "no service for ${timer##*/}"
        grep -q '^\[Install\]' "$timer" || fail "${timer##*/} has no [Install] section"
    done
}

@test "units install.sh enables say what pulls them in" {
    local unit
    for unit in "$REPO/$UNITS"/*.{timer,service,socket}; do
        grep -q '^\[Install\]' "$unit" || continue
        grep -q '^WantedBy=' "$unit" || fail "${unit##*/} has [Install] but no WantedBy=, so 'enable' does nothing"
    done
}

@test "session services belong to the Hyprland session, not to the login" {
    local unit
    for unit in "$REPO/$UNITS"/*.service; do
        grep -q '^\[Install\]' "$unit" || continue
        grep -qx 'WantedBy=hyprland-session.target' "$unit" || fail "${unit##*/} is not wanted by hyprland-session.target"
        grep -qx 'PartOf=hyprland-session.target' "$unit" || fail "${unit##*/} does not stop with hyprland-session.target"
        grep -qE '^After=.*\bhyprland-session\.target\b' "$unit" || fail "${unit##*/} lacks After=hyprland-session.target and would block session startup (quickshell/lockscreen)"
    done
}

@test "quickshell WatchdogSec covers kernel pm_freeze_timeout plus a full QML Timer interval" {
    run python3 -B - "$REPO" <<'EOF'
import re, sys
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
svc = (repo / "home/.config/systemd/user/quickshell.service").read_text(encoding="utf-8")
qml = (repo / "home/.config/quickshell/shell.qml").read_text(encoding="utf-8")

m_wd = re.search(r"^WatchdogSec=(\d+)$", svc, re.M)
assert m_wd, "quickshell.service missing WatchdogSec=<seconds>"
watchdog_sec = int(m_wd.group(1))

m_timer = re.search(r"Timer\s*\{[^{}]*\binterval:\s*(\d+)[^{}]*WATCHDOG=1", qml, re.S)
assert m_timer, "shell.qml missing WATCHDOG=1 Timer interval"
interval_sec = int(m_timer.group(1)) / 1000.0

# Linux pm_freeze_timeout is 20s; QtQuick.Timer drops freeze time, so worst-case monotonic gap
# after an aborted suspend is 20s + full interval (+ sync/resume jitter).
min_watchdog = 20.0 + interval_sec + 10.0
assert watchdog_sec >= min_watchdog, (
    f"WatchdogSec={watchdog_sec}s too tight for 20s pm_freeze_timeout + {interval_sec:g}s Timer "
    f"(need >= {min_watchdog:g}s)"
)
assert interval_sec * 2 <= watchdog_sec, (
    f"watchdog Timer interval {interval_sec:g}s must be <= half of WatchdogSec={watchdog_sec}s"
)
EOF
    assert_status 0
}

@test "install.sh enables external units that the package lists install" {
    local pkg
    for pkg in hypridle hyprpolkitagent hyprsunset; do
        grep -q "enable $pkg.service" "$REPO/install.sh" || fail "install.sh does not enable $pkg.service"
        grep -qx "$pkg" "$REPO/packages.txt" || fail "packages.txt does not install $pkg"
    done
}

@test "every /etc config has its package in the lists" {
    # config under etc/ -> the package that reads it
    local -A owner=(
        [etc/systemd/zram-generator.conf]=zram-generator
        [etc/pam.d/quickshell]=quickshell
        [etc/xdg/reflector/reflector.conf]=reflector
    )
    local file
    for file in "${!owner[@]}"; do
        [[ -f "$REPO/$file" ]] || fail "$file is gone: drop it from this test"
        grep -qx "${owner[$file]}" "$REPO/packages.txt" || fail "$file needs ${owner[$file]}, which packages.txt does not install"
    done
}

@test "no listed package needs a repository that install.sh does not enable" {
    need pacman
    pacman -Si pacman >/dev/null 2>&1 || skip_or_fail "no pacman sync database"
    local pkgs
    mapfile -t pkgs < <(listed_packages "$REPO"/{packages.txt,packages-laptop.txt})
    local outside
    outside="$(pacman -Si "${pkgs[@]}" 2>/dev/null | awk '/^Repository/ {repo=$3} /^Name/ && repo != "core" && repo != "extra" {print $3 " (" repo ")"}')"
    [[ -z "$outside" ]] || fail "not in core/extra, which is all a fresh pacman.conf enables:" "$outside"
}

@test "units the session target pulls in exist" {
    local unit
    for unit in $(sed -n 's/^Wants=//p' "$REPO/$UNITS/hyprland-session.target.d/session.conf"); do
        [[ -f "$REPO/$UNITS/$unit" ]] || fail "hyprland-session.target wants $unit, which is not in the repo"
    done
}

@test "systemd drop-ins use absolute Exec paths" {
    local bad
    bad="$(cd "$REPO" && grep -rnE '^\s*Exec(Start|Reload|Stop)\s*=\s*-?[^/%/\s]' "$UNITS" --include='*.conf' || true)"
    [[ -z "$bad" ]] || fail "relative Exec path in systemd drop-in:" "$bad"
}

@test "shell scripts use locale-safe EPOCHREALTIME" {
    local bad
    bad="$(cd "$REPO" && grep -rnF '${EPOCHREALTIME/./}' home install etc 2>/dev/null || true)"
    [[ -z "$bad" ]] || fail "use \${EPOCHREALTIME/[.,]/} so commas in European locales work:" "$bad"
}

@test "systemd accepts the unit files" {
    need systemd-analyze
    export HOME="$BATS_TEST_TMPDIR/home"
    export XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run"
    # Not this machine's units and drop-ins.
    export XDG_CONFIG_HOME="$HOME/.config"
    mkdir -p "$HOME/.config/systemd" "$HOME/.local" "$XDG_RUNTIME_DIR"
    cp -R "$REPO/$UNITS" "$HOME/.config/systemd/user"
    cp -R "$REPO/home/.local/bin" "$HOME/.local/bin"
    cp -R "$REPO/home/.local/libexec" "$HOME/.local/libexec"
    cd "$HOME/.config/systemd/user"
    run systemd-analyze --user verify ./*.service ./*.timer ./*.socket
    [[ "$output" != *"Failed to initialize manager"* ]] || skip "systemd cannot start a user manager here"
    # A system binary that is simply not installed on this machine is not a unit bug.
    local problems
    problems="$(grep -vE 'Command /usr/bin/\S+ is not executable|^$' <<<"$output" || true)"
    [[ -z "$problems" ]] || fail "$problems"
}

# --- apply-ui ----------------------------------------------------------------

render_ui_to_tmp() {
    export HOME="$BATS_TEST_TMPDIR/home"
    export XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/config"
    export XDG_STATE_HOME="$BATS_TEST_TMPDIR/state"
    mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"
    cp -R "$REPO/home/.config/ui" "$XDG_CONFIG_HOME/ui"
    run python3 "$REPO/home/.local/libexec/hal/apply-ui" --no-reload
    assert_status 0
}

@test "apply-ui renders all templates cleanly with no unexpanded tokens" {
    render_ui_to_tmp
    python3 - "$REPO/home/.local/libexec/hal/apply-ui" "$XDG_CONFIG_HOME" <<'EOF'
import ast, json, pathlib, re, sys
apply_ui, cfg = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
tree = ast.parse(apply_ui.read_text(encoding="utf-8"))
targets = ["quickshell/ui.json"]
for node in tree.body:
    if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == "TEMPLATES" for t in node.targets):
        targets.extend(ast.literal_eval(node.value).values())
token_re = re.compile(r"@[a-z0-9_]+@")
for rel in targets:
    p = cfg / rel
    assert p.is_file(), f"missing rendered output: {rel}"
    txt = p.read_text(encoding="utf-8")
    assert txt.strip(), f"empty rendered output: {rel}"
    assert not token_re.search(txt), f"unexpanded token in {rel}"
json.loads((cfg / "quickshell/ui.json").read_text(encoding="utf-8"))
EOF
}

# --- stow --------------------------------------------------------------------

# stow_ignored PACKAGE: paths stow refuses to link, with every directory
# already present in the target so nothing is hidden behind a folded dir link.
stow_ignored() {
    local target="$BATS_TEST_TMPDIR/target-$1" dir
    while IFS= read -r dir; do mkdir -p "$target/$dir"; done < <(cd "$REPO/$1" && find . -type d -not -path '*/node_modules*')
    (cd "$REPO" && stow --verbose=4 --simulate --target "$target" "$1" 2>&1) |
        sed -n 's/^ *Ignoring path \(.*\) due to .*/\1/p' | sort -u
}

@test "tracked symlinks point at files that exist" {
    # repo_files skips them (-f follows the link), so nothing else would notice.
    local f bad=0
    while IFS= read -r f; do
        [[ -e "$REPO/$f" ]] || { echo "$f -> $(readlink "$REPO/$f") is broken" >&2; bad=1; }
    done < <(git -C "$REPO" ls-files -s | awk '$1 == 120000 { print $4 }')
    [[ "$bad" -eq 0 ]]
}

@test "stow links every tracked file except the ones meant to stay in the repo" {
    need stow
    # Docs, machine-local files, and the default ui.toml seed stay unlinked so
    # runtime edits never dirty the repo.
    local allowed='^((.*/)?README\.md|\.config/hypr/local\.lua|\.config/mimeapps\.list|\.config/ui/ui\.toml)$'
    local path bad=0
    while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        git -C "$REPO" ls-files --error-unmatch "home/$path" >/dev/null 2>&1 || continue
        [[ "$path" =~ $allowed ]] && continue
        echo "home/$path is tracked but .stowrc keeps stow from linking it" >&2
        bad=1
    done < <(stow_ignored home)
    [[ "$bad" -eq 0 ]]
}

@test "every apply-ui rendered target is untracked in git and cleaned in hal-update.sh" {
    local target bad=0
    while IFS= read -r target; do
        [[ -n "$target" ]] || continue
        if git -C "$REPO" ls-files --error-unmatch "home/.config/$target" >/dev/null 2>&1; then
            echo "apply-ui rendered output home/.config/$target should not be tracked in git" >&2
            bad=1
        fi
        if ! grep -qF "$target" "$REPO/home/.local/lib/dotfiles/hal-update.sh"; then
            echo "apply-ui target $target is missing from hal-update.sh rendered cleanup" >&2
            bad=1
        fi
    done < <(python3 -c '
import ast, pathlib
tree = ast.parse(pathlib.Path("'"$REPO"'/home/.local/libexec/hal/apply-ui").read_text())
for node in tree.body:
    if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == "TEMPLATES" for t in node.targets):
        for v in ast.literal_eval(node.value).values():
            print(v)
print("quickshell/ui.json")
')
    [[ "$bad" -eq 0 ]]
}

@test "stow never links secrets or machine-local files" {
    need stow
    local pkg_dir="$BATS_TEST_TMPDIR/pkgs" target="$BATS_TEST_TMPDIR/home"
    mkdir -p "$pkg_dir/fix/.ssh" "$pkg_dir/fix/.config/hypr" "$target/.ssh" "$target/.config/hypr"
    cp "$REPO/.stowrc" "$pkg_dir/.stowrc"
    local secret=(.env .env.local .env-production .ssh/id_ed25519 .ssh/id_rsa .ssh/id_ed25519.pub .ssh/known_hosts
        .ssh/known_hosts.old service.json backup.conf config.local .zshrc.local .zsh_history .config/hypr/local.lua)
    local wanted=(.zshenv .ssh/config.example .config/hypr/local.lua.example .config/hypr/hyprland.lua)
    local f
    for f in "${secret[@]}" "${wanted[@]}"; do : >"$pkg_dir/fix/$f"; done
    (cd "$pkg_dir" && stow --target "$target" fix)

    local bad=0
    for f in "${secret[@]}"; do
        [[ ! -e "$target/$f" ]] || { echo "linked although it must stay private: $f" >&2; bad=1; }
    done
    for f in "${wanted[@]}"; do
        [[ -e "$target/$f" ]] || { echo "not linked although it is an ordinary dotfile: $f" >&2; bad=1; }
    done
    [[ "$bad" -eq 0 ]]
}

@test "stowing home leaves no dangling links" {
    need stow
    local target="$BATS_TEST_TMPDIR/target"
    mkdir -p "$target"
    (cd "$REPO" && stow --target "$target" home)
    [[ -z "$(find "$target" -xtype l)" ]] || fail "dangling links:" "$(find "$target" -xtype l)"
}

# --- package lists -----------------------------------------------------------

listed_packages() {
    sed -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$@" | grep -vE '^(#|$)'
}

@test "package lists have no duplicates or malformed names" {
    local lists=("$REPO"/{packages.txt,packages-laptop.txt})
    local dups
    dups="$(listed_packages "${lists[@]}" | sort | uniq -d)"
    [[ -z "$dups" ]] || fail "listed more than once:" "$dups"
    local odd
    odd="$(listed_packages "${lists[@]}" | grep -vE '^[a-z0-9@._+-]+$' || true)"
    [[ -z "$odd" ]] || fail "not a package name:" "$odd"
    odd="$(listed_packages "$REPO/flatpak.txt" | grep -vE '^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+){2,}$' || true)"
    [[ -z "$odd" ]] || fail "not a flatpak app id:" "$odd"
}

@test "official packages exist in the pacman repositories" {
    need pacman
    pacman -Si pacman >/dev/null 2>&1 || skip_or_fail "no pacman sync database"
    local pkgs
    mapfile -t pkgs < <(listed_packages "$REPO"/{packages.txt,packages-laptop.txt})
    run pacman -Si "${pkgs[@]}"
    local missing
    missing="$(grep -E "^error: package '.*' was not found" <<<"$output" || true)"
    [[ -z "$missing" ]] || fail "$missing"
}

@test "packages built here are not in the official repositories" {
    need pacman
    pacman -Si pacman >/dev/null 2>&1 || skip_or_fail "no pacman sync database"
    local pkgs=() dir
    for dir in "$REPO"/home/.local/share/pkgbuilds/*/; do
        pkgs+=("$(basename "$dir")")
    done
    local official
    official="$(pacman -Si "${pkgs[@]}" 2>/dev/null | awk '/^Name[[:space:]]*:/ { print $3 }')"
    [[ -z "$official" ]] || fail "now in official repos (move from home/.local/share/pkgbuilds to packages.txt):" "$official"
}

@test "every PKGBUILD says where its newest release is" {
    local f
    for f in "$REPO"/home/.local/share/pkgbuilds/*/PKGBUILD; do
        grep -q '^_latest()' "$f" || fail "${f#"$REPO"/} has no _latest"
    done
}

@test "the package lists install every program the scripts and units need" {
    need pacman pactree
    pacman -Si pacman >/dev/null 2>&1 || skip_or_fail "no pacman sync database"
    # Programs the dotfiles call. Keep in step with the scripts; optional
    # tools guarded by `command -v` (showtime, fwupdmgr, ...) are left out.
    local needed=(
        qs notify-send nmcli brightnessctl checkupdates pacdiff paccache cliphist wl-copy wl-paste
        hyprctl Hyprland hypridle hyprsunset hyprpicker pw-record sox uv flock jq grim slurp socat
        tesseract canberra-gtk-play satty gpu-screen-recorder gsr-cli pactl wpctl v4l2-ctl powerprofilesctl
        curl playerctl stow python3 dconf systemd-inhibit xdg-open ghostty flatpak git
    )
    # Not here: the browser and the specials' apps (catalog.toml, checked above) and
    # the terminal's tools (.files' packages-arch.txt).
    # Not installable from a list: prime-run only matters on NVIDIA machines.
    local unit_bins
    mapfile -t unit_bins < <(grep -ohE '^Exec[A-Za-z]*=-?/usr/bin/[A-Za-z0-9_.-]+' "$REPO/$UNITS"/*.service | sed 's|.*/||' | sort -u)

    local tree_dir="$BATS_TEST_TMPDIR/pactree"
    mkdir -p "$tree_dir"
    { listed_packages "$REPO"/{packages.txt,packages-laptop.txt}; ls "$REPO/home/.local/share/pkgbuilds"; echo base; } |
        sort -u |
        xargs -P "$(nproc 2>/dev/null || echo 4)" -I{} sh -c '
            out="$2/$1"
            pactree -lu "$1" >"$out" 2>/dev/null || pactree -slu "$1" >"$out" 2>/dev/null || printf "%s\n" "$1" >"$out"
        ' _ {} "$tree_dir"
    local provided
    provided="$(sort -u "$tree_dir"/*)"

    local cmd path owner bad=0
    for cmd in "${needed[@]}" "${unit_bins[@]}"; do
        path="$(command -v "$cmd" 2>/dev/null)" || { echo "skipping $cmd: not installed here" >&3; continue; }
        owner="$(pacman -Qqo "$path" 2>/dev/null)" || continue
        if ! grep -qxF "$owner" <<<"$provided"; then
            echo "'$cmd' comes from '$owner', which no package list installs" >&2
            bad=1
        fi
    done
    [[ "$bad" -eq 0 ]]
}

# --- misc --------------------------------------------------------------------

@test "the default wallpaper that 'wallpaper init' falls back to is in the repo" {
    [[ -s "$REPO/home/.config/hypr/wallpapers/github.webp" ]]
}

@test "example files keep their real counterparts out of git" {
    local example real
    while IFS= read -r example; do
        real="${example%.example}"
        git -C "$REPO" check-ignore -q "$real" || fail "$real would be committed (not in .gitignore), but $example suggests it is machine-local"
    done < <(repo_files '*.example')
}

@test "VERSION is valid SemVer and matches hal --version" {
    local ver
    [[ -s "$REPO/VERSION" ]] || fail "missing root VERSION file"
    ver="$(tr -d '[:space:]' <"$REPO/VERSION")"
    [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || fail "VERSION is not valid SemVer: $ver"
    run "$REPO/home/.local/bin/hal" --version
    assert_status 0
    [[ "$output" == "hal $ver" ]] || fail "hal --version ($output) != hal $ver"
}

run_py_repo_scan() {
    run python3 -B -c '
import json, re, subprocess, sys
from pathlib import Path
SKIP_EXT = (".md", ".txt", ".json", ".toml", ".css", ".png", ".jpg", ".webp", ".qsb")
repo = Path(sys.argv[1]).resolve()
def iter_files(*paths, skip_ext=SKIP_EXT):
    for rel in subprocess.check_output(["git", "-C", str(repo), "ls-files", *paths], text=True).splitlines():
        p = repo / rel
        if not p.is_file() or (skip_ext and rel.endswith(skip_ext)):
            continue
        try:
            yield rel, p.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
errors = []
exec(sys.stdin.read())
if errors:
    sys.exit("\n".join(errors))
' "$REPO" "$@"
}

@test "cross-boundary CLI flags to apply-ui and apply-apps are valid" {
    run_py_repo_scan <<'EOF'
ui_src = (repo / "home/.local/libexec/hal/apply-ui").read_text(encoding="utf-8")
apps_src = (repo / "home/.local/libexec/hal/apply-apps").read_text(encoding="utf-8")

# Extract accepted --flags directly from apply-ui's option validator and apply-apps's parser.
ui_val = ui_src.split("def main():", 1)[1].split("unknown option:", 1)[0]
ui_flags = {f.rstrip("=") for f in re.findall(r'"(--[a-z0-9-]+=?)"', ui_val)} | {"--help", "-h"}
apps_flags = set(re.findall(r'add_argument\([^)]*"(--[a-z0-9-]+)"', apps_src)) | {"--help", "-h"}
valid = {"apply-ui": ui_flags, "apply-apps": apps_flags}

for rel, txt in iter_files("home", "install"):
    if rel in ("home/.local/libexec/hal/apply-ui", "home/.local/libexec/hal/apply-apps"):
        continue
    for lineno, line in enumerate(txt.splitlines(), 1):
        if line.strip().startswith(("#", "//", "/*", "*")):
            continue
        for tool in ("apply-ui", "apply-apps"):
            if tool not in line:
                continue
            for flag in re.findall(r'(?:["\'\s,])(--[a-z0-9-]+)', line.split(tool, 1)[1]):
                if flag not in valid[tool]:
                    errors.append(f"{rel}:{lineno}: passes unknown flag {flag!r} to {tool} (valid: {sorted(valid[tool])})")
EOF
    assert_status 0
}

@test "ui.json keys read in Theme.qml and Python consumers exist in rendered ui.json" {
    render_ui_to_tmp
    run_py_repo_scan "$XDG_CONFIG_HOME/quickshell/ui.json" <<'EOF'
ui = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))

# 1. Theme.qml: every ui?.<section>?.<key> or ui.<section>.<key> must exist in ui.json.
theme = (repo / "home/.config/quickshell/Theme.qml").read_text(encoding="utf-8")
for lineno, line in enumerate(theme.splitlines(), 1):
    for sec, key in re.findall(r'\bui\??\.([a-z_]+)\??\.([a-zA-Z0-9_]+)\b', line):
        if sec not in ui:
            errors.append(f"Theme.qml:{lineno}: unknown ui.json section {sec!r}")
        elif isinstance(ui[sec], dict) and key not in ui[sec]:
            errors.append(f"Theme.qml:{lineno}: unknown ui.json key {sec}.{key}")

# 2. Python consumers that read ui.json: check .get("<key>") on colors/derived/font/opacity/border dicts.
for rel, txt in iter_files("home/.local", skip_ext=()):
    if "ui.json" not in txt:
        continue
    for lineno, line in enumerate(txt.splitlines(), 1):
        for sec, key in re.findall(r'\.get\(["\'](colors|derived|font|opacity|border|theme)["\'][^)]*\)\.get\(["\']([a-zA-Z0-9_]+)["\']', line):
            if isinstance(ui.get(sec), dict) and key not in ui[sec]:
                errors.append(f"{rel}:{lineno}: unknown ui.json key {sec}.{key}")
EOF
    assert_status 0
}

@test "hyprctl dispatch calls use Lua syntax rather than legacy hyprlang keywords" {
    run_py_repo_scan <<'EOF'
bad_legacy = re.compile(r'hyprctl["\']?\s*,?\s*["\']?dispatch["\']?\s*,?\s*["\']?\s*(exit|exec|dpms|killactive|movetoworkspace|workspace|swapwindow|togglefloating|fullscreen)\b')
for rel, txt in iter_files("home", "install"):
    for lineno, line in enumerate(txt.splitlines(), 1):
        s = line.strip()
        if not s.startswith(("#", "//", "--")) and bad_legacy.search(line):
            errors.append(f"{rel}:{lineno}: legacy hyprlang hyprctl dispatch syntax (must use hl.dsp.*): {s}")
EOF
    assert_status 0
}

@test "launcher lock command matches /screensaver keyword (HAL-390)" {
    grep -qE 'id: "lock".*keywords: "[^"]*\bscreensaver\b' "$REPO/home/.config/quickshell/Commands.qml"
}

@test "IPC/CLI/Help/Completion contract schema agrees across all 4 surfaces" {
    run python3 -B -m unittest discover -s "$BATS_TEST_DIRNAME/tools/py" -p 'test_contract_fuzz.py'
    assert_status 0
}

@test "system audio, ghostty service, and hyprland polkit regression guards stay intact" {
    grep -q 'monitor\.alsa\.reserve-device\s*=\s*disabled' \
        "$REPO/home/.config/wireplumber/wireplumber.conf.d/54-no-device-reservation.conf"
    grep -q 'Type=notify' "$REPO/home/.config/systemd/user/app-com.mitchellh.ghostty.service.d/override.conf"
    grep -q -- '--initial-window=false' "$REPO/home/.config/systemd/user/app-com.mitchellh.ghostty.service.d/override.conf"
    grep -qx 'Restart=on-failure' "$REPO/home/.config/systemd/user/app-com.mitchellh.ghostty.service.d/override.conf"
    grep -qE '^RestartSec=1s?$' "$REPO/home/.config/systemd/user/app-com.mitchellh.ghostty.service.d/override.conf"
    grep -q 'hyprpolkitagent' "$REPO/install.sh"
    grep -qx 'hyprpolkitagent' "$REPO/packages.txt"
}

@test "regression_ledger.yaml covers all historical classes and every listed test_id exists" {
    run python3 -B - "$REPO" <<'EOF'
import ast, re, sys
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
classes: list[dict] = []
cur: dict | None = None
list_key: str | None = None
def unquote(val: str) -> str:
    val = val.strip()
    return val[1:-1] if len(val) >= 2 and val[0] == val[-1] and val[0] in "\"'" else val

for raw in (repo / "tests/regression_ledger.yaml").read_text(encoding="utf-8").splitlines():
    s = raw.strip()
    if not s or s.startswith("#"):
        continue
    if s.startswith("- id:"):
        cur = {"id": unquote(s.split(":", 1)[1]), "commits": [], "test_ids": []}
        classes.append(cur)
        list_key = None
    elif cur is not None and s in ("commits:", "test_ids:"):
        list_key = s[:-1]
    elif cur is not None and list_key and s.startswith("- "):
        cur[list_key].append(unquote(s[2:]))
    elif not s.startswith("- "):
        list_key = None
assert len(classes) >= 35, f"expected >=35 regression classes, got {len(classes)}"

total_commits = sum(len(c.get("commits") or []) for c in classes)
assert total_commits >= 132, f"ledger tracks only {total_commits} commits (expected >=132)"

# Build index of all real test_ids across .bats, .py, and .mjs.
existing: set[str] = set()
for bats_file in (repo / "tests").glob("*.bats"):
    rel = bats_file.relative_to(repo).as_posix()
    for m in re.finditer(r'^@test\s+"([^"]+)"', bats_file.read_text(encoding="utf-8"), re.M):
        existing.add(f"{rel}::{m.group(1)}")

for py_file in (repo / "tests/tools/py").glob("test_*.py"):
    rel = py_file.relative_to(repo).as_posix()
    tree = ast.parse(py_file.read_text(encoding="utf-8"))
    for node in tree.body:
        if isinstance(node, ast.ClassDef):
            for item in node.body:
                if isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)) and item.name.startswith("test_"):
                    existing.add(f"{rel}::{node.name}.{item.name}")

mjs_file = repo / "tests/tools/unit_js.mjs"
if mjs_file.is_file():
    rel = mjs_file.relative_to(repo).as_posix()
    for m in re.finditer(r'^test\(\s*"([^"]+)"', mjs_file.read_text(encoding="utf-8"), re.M):
        existing.add(f"{rel}::{m.group(1)}")

missing = []
seen_ids = set()
for entry in classes:
    cid = entry.get("id")
    assert cid and cid not in seen_ids, f"missing or duplicate class id: {cid}"
    seen_ids.add(cid)
    tids = entry.get("test_ids") or []
    assert tids, f"regression class {cid} has no test_ids"
    for tid in tids:
        assert not str(tid).startswith("GAP:"), f"unresolved GAP in {cid}: {tid}"
        if tid not in existing:
            missing.append(f"{cid} -> {tid}")

assert not missing, "regression_ledger.yaml references missing test_id(s):\n" + "\n".join(missing)
EOF
    assert_status 0
}
