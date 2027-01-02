#!/usr/bin/env bats
# Unit and regression tests for JS modules, Python tools, and shell scripts.

load helpers

make_stub() {
    local dst="$1/$2"
    {
        printf '#!/usr/bin/env bash\n'
        if (($# >= 3)); then
            printf '%s\n' "$3"
        else
            cat
        fi
    } >"$dst"
    chmod +x "$dst"
}

setup_bin_env() {
    fakebin="$BATS_TEST_TMPDIR/bin"
    rundir="$BATS_TEST_TMPDIR/run"
    mkdir -p "$fakebin" "$rundir"
}

setup_capture_env() {
    setup_bin_env
    fakehome="$BATS_TEST_TMPDIR/home"
    cfg="$BATS_TEST_TMPDIR/cfg"
    mkdir -p "$fakehome/.local/lib/dotfiles" "$cfg"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"
    cp -r "$REPO/home/.config/ui" "$cfg/ui"
    XDG_CONFIG_HOME="$cfg" python3 "$REPO/home/.local/libexec/hal/apply-ui" --no-reload >/dev/null
}

run_env() {
    local -a vars=(PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir")
    [[ -n "${fakehome:-}" ]] && vars+=(HOME="$fakehome")
    [[ -n "${cfg:-}" ]] && vars+=(XDG_CONFIG_HOME="$cfg")
    run env "${vars[@]}" "$@"
}

setup_sysupdate_env() {
    fakebin="$BATS_TEST_TMPDIR/bin"
    fakehome="$BATS_TEST_TMPDIR/home"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$fakehome/.local/share/zinit/zinit.git"
    cp "$REPO/home/.local/lib/dotfiles/"*.sh "$fakehome/.local/lib/dotfiles/"
    printf '# stub\n' >"$fakehome/.local/share/zinit/zinit.git/zinit.zsh"
}

run_sysupdate() {
    run env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u HYPRLAND_INSTANCE_SIGNATURE \
        PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" \
        XDG_CONFIG_HOME="$fakehome/.config" XDG_STATE_HOME="$BATS_TEST_TMPDIR/state" \
        XDG_DATA_HOME="$fakehome/.local/share" PACMAN_LOG="$BATS_TEST_TMPDIR/no-pacman.log" \
        "$REPO/home/.local/libexec/hal/sysupdate"
}

stub_hyprpicker() {
    local pid_file="$1" op="${2:->>}"
    make_stub "$fakebin" hyprpicker "printf '%d\n' \"\$\$\" $op\"$pid_file\"; exec sleep 30"
}

stub_slurp() {
    make_stub "$fakebin" slurp "${1:-echo '10,20 100x200'}"
}

@test "quickshell JS modules pass unit tests" {
    need node
    run node "$BATS_TEST_DIRNAME/tools/unit_js.mjs" "$REPO"
    assert_status 0
}

@test "SettingsModel generated settings.lua and displays.lua load cleanly in Lua" {
    need node
    need lua
    local out_dir="$BATS_TEST_TMPDIR/lua-rt"
    mkdir -p "$out_dir"
    run node -e '
        const fs = require("fs"), vm = require("vm");
        const src = fs.readFileSync(process.argv[1], "utf8").replace(/^\.pragma .*$/m, "");
        const ctx = vm.createContext({ Math, Date, JSON, String, Number, Array, Object, RegExp, parseFloat, isNaN, isFinite });
        vm.runInContext(src, ctx);
        fs.writeFileSync(process.argv[2] + "/settings.lua", ctx.formatTable("-- test\n", {
            "general:layout": "\"dwindle\"", "input:sensitivity": "-0.5", "misc:vrr": "1",
        }, true));
        fs.writeFileSync(process.argv[2] + "/displays.lua", ctx.formatTable("-- test\n", {
            "desc:Monitor \"A\"": { mode: "2560x1440@144.00", scale: 1.25, vrr: 2 },
            "eDP-1": { mode: "1920x1080@60.00", scale: 1, transform: 0 },
        }, false));
    ' "$REPO/home/.config/quickshell/SettingsModel.js" "$out_dir"
    assert_status 0
    OUT_DIR="$out_dir" run lua -e '
        local dir = os.getenv("OUT_DIR")
        local s = dofile(dir .. "/settings.lua")
        assert(s["general:layout"] == "dwindle" and s["input:sensitivity"] == -0.5 and s["misc:vrr"] == 1)
        local d = dofile(dir .. "/displays.lua")
        assert(d["desc:Monitor \"A\""].scale == 1.25 and d["desc:Monitor \"A\""].vrr == 2)
        assert(d["eDP-1"].mode == "1920x1080@60.00" and d["eDP-1"].transform == 0)
    '
    assert_status 0
}

@test "hyprland Lua navigation, workspace, and special-workspace unit tests pass" {
    need lua
    export HOME="$BATS_TEST_TMPDIR/hypr-lua-home"
    export XDG_CONFIG_HOME="$HOME/.config"
    mkdir -p "$HOME/.config/hypr" "$BATS_TEST_TMPDIR/run"
    run env XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run" lua "$BATS_TEST_DIRNAME/tools/hypr_check.lua" "$REPO"
    assert_status 0
}

@test "hyprland 2000-step deterministic workspace and quickapps simulator holds all invariants" {
    need lua
    local seed="${HAL_SIM_SEED:-1337}"
    run lua "$BATS_TEST_DIRNAME/tools/hypr_sim.lua" "$REPO" --seed "$seed" --steps 2000
    assert_status 0
}

@test "python tools and libraries pass unit tests" {
    run python3 -B -m unittest discover -s "$BATS_TEST_DIRNAME/tools/py" -p 'test_*.py'
    assert_status 0
}

@test "wallpaper list, set, and thumbs work on stowed default wallpapers" {
    need stow
    export HOME="$BATS_TEST_TMPDIR/home"
    export XDG_CACHE_HOME="$BATS_TEST_TMPDIR/cache"
    mkdir -p "$HOME"
    (cd "$REPO" && stow --target "$HOME" home)
    run "$HOME/.local/libexec/hal/wallpaper" list
    assert_status 0
    [[ "$output" == *"github.webp"* ]] || fail "wallpaper list missed stowed default wallpaper:" "$output"

    run "$HOME/.local/libexec/hal/wallpaper" set github
    assert_status 0
    [[ "$(cat "$XDG_CACHE_HOME/wallpaper/current")" == *"github.webp" ]] || fail "wallpaper set stem did not resolve github.webp"

    run "$HOME/.local/libexec/hal/wallpaper" thumbs
    assert_status 0
    [[ "$output" == *$'\t'* ]] || fail "wallpaper thumbs did not output tab-separated pairs:" "$output"
    if command -v ffmpeg >/dev/null 2>&1; then
        [[ "$output" == *"$XDG_CACHE_HOME/wallpaper/thumbs/"*".jpg"* ]] || fail "wallpaper thumbs did not cache JPEG thumbnails:" "$output"
    fi
}

@test "tasks.sh runs steps in parallel, records logs, prints inline details, and aligns multi-phase runs" {
    local log="$BATS_TEST_TMPDIR/tasks.log"
    run bash -c '
        set -euo pipefail
        source "$1/home/.local/lib/dotfiles/common.sh"
        TASKS_LOG="$2"
        source "$1/home/.local/lib/dotfiles/tasks.sh"
        step_ok() { task_status "Working"; task_detail "    pkg  1 → 2"; echo "noisy line"; echo "✓ 1 updated"; }
        step_warn() { echo "⚠ 2 orphans"; }
        step_fail() { echo "boom details"; return 7; }
        task "Alpha" step_ok
        task "Beta" step_warn
        task "Gamma" step_fail
        run_tasks "Testing" 10
        task "LongerName" step_warn
        run_tasks "" 10
        echo "FAILED=$TASKS_FAILED"
    ' _ "$REPO" "$log"
    assert_status 0
    [[ "$(grep -c '^● Testing$' <<<"$output")" == "1" ]] || fail "expected single Testing header:" "$output"
    [[ "$output" == *"✓ Alpha     "* && "$output" == *"1 updated"* ]] || fail "missing aligned ok row:" "$output"
    [[ "$output" == *"│ pkg  1 → 2"* ]] || fail "missing inline detail rail:" "$output"
    [[ "$output" != *"● Alpha"* ]] || fail "unexpected detached detail header:" "$output"
    [[ "$output" == *"⚠ Beta      "* && "$output" == *"2 orphans"* ]] || fail "missing warn row:" "$output"
    [[ "$output" == *"✗ Gamma     "* && "$output" == *"Failed (exit 7)"* ]] || fail "missing fail row:" "$output"
    [[ "$output" == *"│ boom details"* ]] || fail "missing inline failure tail:" "$output"
    [[ "$output" == *"FAILED=1"* ]] || fail "TASKS_FAILED not incremented:" "$output"
    local alpha_line detail_line beta_line
    alpha_line=$(grep -n "✓ Alpha" <<<"$output" | cut -d: -f1)
    detail_line=$(grep -n "│ pkg  1 → 2" <<<"$output" | cut -d: -f1)
    beta_line=$(grep -n "⚠ Beta" <<<"$output" | cut -d: -f1)
    ((alpha_line < detail_line && detail_line < beta_line)) || fail "detail not inline under Alpha:" "$output"
    grep -q "noisy line" "$log" || fail "full step output missing from TASKS_LOG"
}

@test "record-screen clamps camera shape proportionally and offsets top corners below the bar" {
    need jq
    setup_capture_env
    mkdir -p "$cfg/quickshell"
    printf '{"recordCamX":250,"recordCamY":750,"recordCamW":240,"recordCamH":240}\n' >"$cfg/quickshell/prefs.json"

    make_stub "$fakebin" hyprctl <<'EOF'
case "$1" in
monitors)
    echo '[{"x":0,"y":0,"width":1920,"height":1080,"scale":1,"transform":0,"focused":true,"activeWorkspace":{"id":1}}]'
    ;;
workspaces)
    echo "[{\"id\":1,\"hasfullscreen\":${FAKE_FS:-false}}]"
    ;;
esac
EOF

    run_env bash -c '
            set -euo pipefail
            source "$1/home/.local/libexec/hal/record-screen"
            echo "full=$(clamp_cam_size 260 260 1920 1046)"
            echo "small=$(clamp_cam_size 300 300 400 400)"
            echo "top_bar=$(region_safe_top "0,0 1920x1080")"
            echo "top_win=$(region_safe_top "0,34 1920x1046")"
            FAKE_FS=true
            export FAKE_FS
            echo "top_fs=$(region_safe_top "0,0 1920x1080")"
            CAM_X="" CAM_Y="" CAM_W="300" CAM_H="200"
            read_cam_prefs
            echo "prefs_override=$CAM_X $CAM_Y $CAM_W $CAM_H"
        ' _ "$REPO"
    assert_status 0
    [[ "$output" == *"full=260 260"* ]] || fail "unexpected full-screen clamp:" "$output"
    [[ "$output" == *"small=180 180"* ]] || fail "square aspect not preserved on small region:" "$output"
    [[ "$output" == *"top_bar=34"* ]] || fail "bar offset not applied to full monitor:" "$output"
    [[ "$output" == *"top_win=34"* ]] || fail "window below bar shifted unexpectedly:" "$output"
    [[ "$output" == *"top_fs=0"* ]] || fail "fullscreen workspace should not reserve bar:" "$output"
    [[ "$output" == *"prefs_override=250 750 300 200"* ]] || fail "read_cam_prefs failed or clobbered CLI size:" "$output"
}

@test "sysupdate prints per-item detail rows for flatpak, nvim, uv, and zsh and warns on uv errors" {
    setup_sysupdate_env
    mkdir -p "$fakehome/.local/share/nvim/lazy/lazy.nvim"

    make_stub "$fakebin" sudo 'exit 0'
    make_stub "$fakebin" flatpak 'printf " 1.\t[✓]\torg.mozilla.firefox\tstable\tu\tflathub\n"'
    make_stub "$fakebin" nvim <<'EOF'
printf '[catppuccin]   checkout | Previous HEAD position was edefef7 old\n'
printf '[catppuccin]   checkout | HEAD is now at df22a70 new\n'
EOF
    make_stub "$fakebin" uv <<'EOF'
printf 'Updated tool-a v1.0.0 -> v1.1.0\n'
printf 'error: Failed to upgrade tool-b\n'
printf '  cause: Distribution not found\n'
EOF
    make_stub "$fakebin" zsh <<'EOF'
printf 'Updating zsh-users/zsh-autosuggestions\n'
printf '   1234567..abcdef0  master -> origin/master\n'
EOF
    make_stub "$fakebin" tldr 'printf "Cache is already up to date.\n"'
    local compose_dir="$BATS_TEST_TMPDIR/stacks/kaneo"
    local broken_dir="$BATS_TEST_TMPDIR/stacks/broken"
    local podman_state="$BATS_TEST_TMPDIR/podman-pulled"
    mkdir -p "$compose_dir" "$broken_dir" "$fakehome/.config/sysupdate.d"
    make_stub "$fakebin" podman <<EOF
if [[ "\$*" == *"-q"* ]]; then
    printf 'cid1\ncid2\n'
elif [[ "\$*" == *"project.config_files"* ]]; then
    printf 'kaneo|%s|\n' "$compose_dir"
    printf 'broken|%s|\n' "$broken_dir"
elif [[ "\$*" == *"project=broken"* ]]; then
    printf 'broken_web_1|dddddddddddd0000\n'
elif [[ -f "$podman_state" ]]; then
    printf 'kaneo_kaneo_1|bbbbbbbbbbbb9999\n'
    printf 'kaneo_worker_1|cccccccccccc2222\n'
else
    printf 'kaneo_kaneo_1|aaaaaaaaaaaa1111\n'
fi
EOF
    make_stub "$fakebin" podman-compose <<EOF
[[ "\$PWD" == "$broken_dir" ]] && exit 1
[[ "\$1" == "up" ]] && touch "$podman_state"
exit 0
EOF
    make_stub "$fakehome/.config/sysupdate.d" personal-tools.sh 'echo "2 updated"'
    printf '#!/usr/bin/env bash\necho skipped\n' >"$fakehome/.config/sysupdate.d/not-executable.sh"
    for noop in notify-send fwupdmgr pacdiff hyprctl; do
        make_stub "$fakebin" "$noop" 'exit 1'
    done
    make_stub "$fakebin" systemctl 'exit 0'

    run_sysupdate
    assert_status 0
    [[ "$output" != *"Local builds"* ]] || fail "unexpected Local builds section:" "$output"
    [[ "$output" == *"org.mozilla.firefox"* ]] || fail "missing flatpak detail row:" "$output"
    [[ "$output" == *"catppuccin"* && "$output" == *"edefef7 → df22a70"* ]] || fail "missing nvim detail row:" "$output"
    [[ "$output" == *"tool-a"* && "$output" == *"v1.0.0 → v1.1.0"* ]] || fail "missing uv upgrade detail row:" "$output"
    [[ "$output" == *"tool-b"* && "$output" == *"failed: Distribution not found"* ]] || fail "missing uv error detail row:" "$output"
    [[ "$output" == *"⚠"* && "$output" == *"1 updated, 1 failed"* ]] || fail "missing uv warning summary:" "$output"
    [[ "$output" == *"zsh-users/zsh-autosuggestions"* && "$output" == *"1234567 → abcdef0"* ]] || fail "missing zsh detail row:" "$output"
    [[ "$output" != *"Containers"* && ! -f "$podman_state" ]] || fail "sysupdate unexpectedly restarted podman-compose stack:" "$output"
    [[ "$output" == *"personal-tools"* && "$output" == *"2 updated"* ]] || fail "missing sysupdate.d hook row:" "$output"
    [[ "$output" == *"Ignored non-executable hook"* && "$output" == *"not-executable.sh"* ]] || fail "missing non-executable hook warning:" "$output"
    [[ "$(grep -c '^● Updating$' <<<"$output")" == "1" ]] || fail "expected single Updating header:" "$output"
    [[ "$output" != *"● System packages"* && "$output" != *"● Flatpak apps"* && "$output" != *"● Zsh plugins"* && "$output" != *"1 steps"* ]] || fail "unexpected duplicated section header:" "$output"
}

@test "sysupdate step_zsh names updated plugins from git HEAD instead of git Updating hash lines" {
    setup_sysupdate_env
    local plug="$fakehome/.local/share/zinit/plugins/jeffreytse---zsh-vi-mode"
    mkdir -p "$plug"
    git_clean() { env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git "$@"; }
    git_clean -C "$plug" init -q
    git_clean -C "$plug" config user.email "test@example.com"
    git_clean -C "$plug" config user.name "Test"
    printf 'v1\n' >"$plug/plugin.zsh"
    git_clean -C "$plug" add plugin.zsh && git_clean -C "$plug" commit -qm "v1"
    local rev1
    rev1=$(git_clean -C "$plug" rev-parse --short HEAD)

    make_stub "$fakebin" zsh <<EOF
printf 'v2\n' >"$plug/plugin.zsh"
env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$plug" add plugin.zsh
env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$plug" commit -qm "v2"
rev2=\$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$plug" rev-parse --short HEAD)
printf 'Updating %s..%s\nFast-forward\n' "$rev1" "\$rev2"
EOF
    for noop in sudo flatpak nvim uv tldr podman notify-send fwupdmgr pacdiff hyprctl systemctl; do
        make_stub "$fakebin" "$noop" 'exit 0'
    done

    run_sysupdate
    assert_status 0
    local rev2
    rev2=$(git_clean -C "$plug" rev-parse --short HEAD)
    [[ "$output" == *"jeffreytse/zsh-vi-mode"* && "$output" == *"${rev1} → ${rev2}"* ]] || fail "missing plugin name or rev range:" "$output"
    [[ "$output" != *"${rev1}..${rev2}"* ]] || fail "leaked git hash range as plugin name:" "$output"
}

@test "core CLI scripts support --help safely without side effects" {
    local script clean_home="$BATS_TEST_TMPDIR/empty-home"
    mkdir -p "$clean_home"
    for script in "$REPO"/home/.local/bin/* "$REPO"/home/.local/libexec/hal/*; do
        [[ -f "$script" && -x "$script" ]] || continue
        run env HOME="$clean_home" "$script" --help
        assert_status 0
        [[ "${output,,}" == *"usage:"* ]] || fail "${script##*/} --help did not print usage:" "$output"
    done
    local created
    created=$(find "$clean_home" -mindepth 1)
    [[ -z "$created" ]] || fail "--help created files in HOME:" "$created"
}

@test "timer --ring restarts countdown on Repeat action and stays stopped on Stop/close" {
    setup_bin_env
    local log="$BATS_TEST_TMPDIR/systemd-run.log"
    local notify_args="$BATS_TEST_TMPDIR/notify-args.log"

    make_stub "$fakebin" pw-play 'exec sleep 10'
    make_stub "$fakebin" notify-send <<EOF
printf '%s\n' "\$*" >"$notify_args"
echo 42
[[ -n "\${FAKE_ACTION:-}" ]] && echo "\$FAKE_ACTION"
EOF
    make_stub "$fakebin" systemd-run "printf '%s\n' \"\$*\" >>\"$log\""

    # 1. Repeat action spawns a detached transient unit for the same duration.
    rm -f "$log" "$notify_args"
    run_env FAKE_ACTION=repeat "$REPO/home/.local/libexec/hal/timer" --ring 90
    assert_status 0
    grep -q -- "-A repeat=Repeat" "$notify_args" || fail "missing Repeat action in notify-send args"
    grep -q -- "-A stop=Stop" "$notify_args" || fail "missing Stop action in notify-send args"
    [[ -f "$log" ]] || fail "Repeat did not invoke systemd-run"
    grep -q -- "--no-block -- .*timer 90s" "$log" || fail "unexpected systemd-run args:" "$(cat "$log")"
    [[ ! -e "$rundir/timer-ring" ]] || fail "timer-ring file was not cleaned up"

    # 2. Stop action does not restart the timer.
    rm -f "$log"
    run_env FAKE_ACTION=stop "$REPO/home/.local/libexec/hal/timer" --ring 90
    assert_status 0
    [[ ! -f "$log" ]] || fail "Stop should not invoke systemd-run:" "$(cat "$log")"

    # 3. Dismiss/close without action does not restart the timer.
    rm -f "$log"
    run_env FAKE_ACTION="" "$REPO/home/.local/libexec/hal/timer" --ring 90
    assert_status 0
    [[ ! -f "$log" ]] || fail "Close should not invoke systemd-run:" "$(cat "$log")"

    # 4. Named timer writes its name on line 2 of state, shows it in alarm notification, and preserves it on Repeat.
    rm -f "$log" "$notify_args"
    run_env "$REPO/home/.local/libexec/hal/timer" 2m30 Steep tea
    assert_status 0
    [[ "$(sed -n '2p' "$rundir/timer")" == "Steep tea" ]] || fail "expected timer name on line 2:" "$(cat "$rundir/timer")"
    grep -q -- "--ring 150 Steep tea" "$log" || fail "expected named --ring in systemd-run:" "$(cat "$log")"

    rm -f "$log" "$notify_args"
    run_env FAKE_ACTION=repeat "$REPO/home/.local/libexec/hal/timer" --ring 150 "Steep tea"
    assert_status 0
    grep -q -- "Steep tea" "$notify_args" || fail "expected timer name in notify-send:" "$(cat "$notify_args")"
    grep -q -- "--no-block -- .*timer 150s --name Steep tea" "$log" || fail "expected Repeat to preserve timer name:" "$(cat "$log")"
}

@test "record-screen ask_overlay uses IPC, ignores stale answers, and fails fast when Quickshell is unreachable" {
    setup_capture_env

    # 1. Fast-fail when Quickshell is unreachable (must not hang for 60s).
    make_stub "$fakebin" qs 'exit 1'
    local t0=$SECONDS
    run_env bash -c '
            set -euo pipefail
            source "$1/home/.local/libexec/hal/record-screen"
            ask_overlay "countdown 0,0 1920x1080 3" 30
        ' _ "$REPO"
    assert_status 1
    (((SECONDS - t0) < 5)) || fail "ask_overlay hung when Quickshell was unreachable ($((SECONDS - t0))s)"
    [[ "$output" == *"overlay unavailable"* ]] || fail "expected clear unavailable error:" "$output"

    # 2. IPC open + unique tokens + ignoring stale token answer before matching reply.
    make_stub "$fakebin" qs <<'EOF'
[[ "$1" == ipc && "$2" == call && "$3" == recordOverlay ]] || exit 1
case "$4" in
open)
    tok=$5 req=$6
    printf '%s\n' "$tok" >>"$XDG_RUNTIME_DIR/tokens.log"
    count=$(wc -l <"$XDG_RUNTIME_DIR/tokens.log")
    (
        if [[ "$count" == 1 ]]; then
            printf 'stale_tok cancel\n' >"$XDG_RUNTIME_DIR/record_overlay_ans"
            sleep 0.06
        fi
        if [[ "$req" == place* ]]; then
            printf '%s ok 100 200 360 202\n' "$tok" >"$XDG_RUNTIME_DIR/record_overlay_ans"
        else
            printf '%s go\n' "$tok" >"$XDG_RUNTIME_DIR/record_overlay_ans"
        fi
    ) &
    echo "ok"
    ;;
status)
    echo "active"
    ;;
close)
    exit 0
    ;;
esac
EOF

    run_env bash -c '
            set -euo pipefail
            source "$1/home/.local/libexec/hal/record-screen"
            a1=$(ask_overlay "countdown 0,0 1920x1080 3")
            a2=$(ask_overlay "countdown 0,0 1920x1080 3")
            a3=$(ask_overlay "place 0,0 1920x1080 34")
            printf "a1=%s\na2=%s\na3=%s\n" "$a1" "$a2" "$a3"
        ' _ "$REPO"
    assert_status 0
    [[ "$output" == *"a1=go"* ]] || fail "first countdown did not ignore stale token or return go:" "$output"
    [[ "$output" == *"a2=go"* ]] || fail "second identical countdown failed:" "$output"
    [[ "$output" == *"a3=ok 100 200 360 202"* ]] || fail "placement reply parsed incorrectly:" "$output"

    local unique_tokens
    unique_tokens=$(sort -u "$rundir/tokens.log" | wc -l)
    [[ "$unique_tokens" -eq 3 ]] || fail "expected 3 distinct overlay tokens, got $unique_tokens"
}

@test "record-screen resolves camera device preference from prefs.json, env, and CLI" {
    need jq
    setup_capture_env
    mkdir -p "$cfg/quickshell"
    printf '{"recordCamDevice":"/dev/video10"}\n' >"$cfg/quickshell/prefs.json"

    run_env bash -c '
            set -euo pipefail
            source "$1/home/.local/libexec/hal/record-screen"
            CAM_X="" CAM_Y="" CAM_W="" CAM_H="" CAM_DEVICE=""
            read_cam_prefs
            echo "from_prefs=$CAM_DEVICE"
            CAM_DEVICE="/dev/video2"
            read_cam_prefs
            echo "cli_preserved=$CAM_DEVICE"
        ' _ "$REPO"
    assert_status 0
    [[ "$output" == *"from_prefs=/dev/video10"* ]] || fail "read_cam_prefs did not load recordCamDevice:" "$output"
    [[ "$output" == *"cli_preserved=/dev/video2"* ]] || fail "read_cam_prefs clobbered explicit CAM_DEVICE:" "$output"
}

@test "dictation pauses only playing MPRIS players on start and resumes them on stop" {
    setup_capture_env
    local log="$BATS_TEST_TMPDIR/playerctl.log"

    make_stub "$fakebin" playerctl <<'EOF'
if [[ "${1:-}" == "-a" ]]; then
    printf 'music\tPlaying\n'
    printf 'browser.instance1\tPaused\n'
    printf 'playerctld\tPlaying\n'
    exit 0
fi
printf '%s\n' "$*" >>"$PLAYERCTL_LOG"
EOF

    run_env PLAYERCTL_LOG="$log" \
        bash -c '
            set -euo pipefail
            source "$1/home/.local/libexec/hal/dictation"
            pause_media
            printf "PAUSED_FILE=%s\n" "$(cat "$PAUSED_MEDIA")"
            resume_media
            [[ ! -e "$PAUSED_MEDIA" ]] && echo "CLEAN=yes"
        ' _ "$REPO"
    assert_status 0
    [[ "$output" == *"PAUSED_FILE=music"* ]] || fail "expected only music paused:" "$output"
    [[ "$output" == *"CLEAN=yes"* ]] || fail "expected paused file cleaned after resume:" "$output"
    local actions
    actions=$(cat "$log")
    [[ "$actions" == $'-p music pause\n-p music play' ]] || fail "unexpected playerctl calls:" "$actions"
}

@test "record-screen notify_saved offers Copy path and Go to file actions and dispatches them" {
    setup_capture_env
    local clip="$BATS_TEST_TMPDIR/clip.txt"
    local open_log="$BATS_TEST_TMPDIR/open.log"
    local notify_args="$BATS_TEST_TMPDIR/notify.args"
    touch "$BATS_TEST_TMPDIR/clip.mp4"

    make_stub "$fakebin" notify-send 'printf "%s\n" "$*" >"$NOTIFY_ARGS"; printf "%s\n" "$FAKE_ACTION"'
    make_stub "$fakebin" wl-copy 'cat >"$CLIP_FILE"'
    make_stub "$fakebin" xdg-mime 'echo "yazi.desktop"'
    make_stub "$fakebin" yazi 'exit 0'
    make_stub "$fakebin" ghostty 'printf "%s\n" "$*" >"$OPEN_LOG"'

    run_env NOTIFY_ARGS="$notify_args" CLIP_FILE="$clip" OPEN_LOG="$open_log" FAKE_ACTION=copy \
        bash -c 'source "$1/home/.local/libexec/hal/record-screen"; notify_saved "$2"' _ "$REPO" "$BATS_TEST_TMPDIR/clip.mp4"
    assert_status 0
    grep -q -- "-A copy=Copy path" "$notify_args" || fail "missing Copy path action:" "$(cat "$notify_args")"
    grep -q -- "-A reveal=Go to file" "$notify_args" || fail "missing Go to file action:" "$(cat "$notify_args")"
    [[ "$(cat "$clip")" == "$BATS_TEST_TMPDIR/clip.mp4" ]] || fail "wl-copy did not receive file path:" "$(cat "$clip")"

    run_env NOTIFY_ARGS="$notify_args" CLIP_FILE="$clip" OPEN_LOG="$open_log" FAKE_ACTION=reveal \
        bash -c 'source "$1/home/.local/libexec/hal/record-screen"; notify_saved "$2"; sleep 0.05' _ "$REPO" "$BATS_TEST_TMPDIR/clip.mp4"
    assert_status 0
    grep -q -- "+new-window -e yazi $BATS_TEST_TMPDIR/clip.mp4" "$open_log" || fail "reveal did not launch yazi on file:" "$(cat "$open_log")"
}

@test "record-screen mic loopback follows default source changes while recording" {
    setup_capture_env
    local default="$BATS_TEST_TMPDIR/default_source"
    local log="$BATS_TEST_TMPDIR/pactl.log"
    printf 'micA\n' >"$default"
    : >"$log"

    make_stub "$fakebin" pactl <<'EOF'
case "$1" in
get-default-source) cat "$DEFAULT_SOURCE_FILE" ;;
load-module)
    printf 'load %s\n' "$*" >>"$CALL_LOG"
    echo 99
    ;;
unload-module)
    printf 'unload %s\n' "$2" >>"$CALL_LOG"
    ;;
esac
EOF
    make_stub "$fakebin" wpctl 'echo "Volume: 1.00"'

    run_env DEFAULT_SOURCE_FILE="$default" CALL_LOG="$log" \
        bash -c '
            set -euo pipefail
            source "$1/home/.local/libexec/hal/record-screen"
            # At recording start set_mic_audio on runs before gpu-screen-recorder exists.
            recorder_running() { return 1; }
            watcher=""
            trap '\''[[ -z "$watcher" ]] || kill "$watcher" 2>/dev/null || true'\'' EXIT
            set_mic_audio on
            watcher=$(<"$MIC_WATCH_PID_FILE")
            echo "stored=$(<"$MIC_SOURCE_FILE")"
            printf "micB\n" >"$DEFAULT_SOURCE_FILE"
            for _ in $(seq 1 30); do
                [[ "$(<"$MIC_SOURCE_FILE")" == micB ]] && break
                sleep 0.1
            done
            sleep 0.6
            echo "after=$(<"$MIC_SOURCE_FILE")"
            echo "watcher_before_off=$(kill -0 "$watcher" 2>/dev/null && echo alive || echo dead)"
            set_mic_audio off
            sleep 0.2
            echo "watcher_after_off=$(kill -0 "$watcher" 2>/dev/null && echo alive || echo dead)"
            echo "loop_left=$([[ -e "$MIC_LOOP_FILE" ]] && echo yes || echo no)"
            echo "source_left=$([[ -e "$MIC_SOURCE_FILE" ]] && echo yes || echo no)"
        ' _ "$REPO"
    assert_status 0
    [[ "$output" == *"stored=micA"* ]] || fail "initial source not stored:" "$output"
    [[ "$output" == *"after=micB"* ]] || fail "source not updated after switch:" "$output"
    [[ "$output" == *"watcher_before_off=alive"* ]] || fail "watcher died before recording started:" "$output"
    [[ "$output" == *"watcher_after_off=dead"* ]] || fail "watcher survived mic off:" "$output"
    [[ "$output" == *"loop_left=no"* ]] || fail "mic loop module left behind:" "$output"
    [[ "$output" == *"source_left=no"* ]] || fail "mic source file left behind:" "$output"
    local expected
    expected=$'load load-module module-loopback source=micA sink=record_mix latency_msec=20\nunload 99\nload load-module module-loopback source=micB sink=record_mix latency_msec=20\nunload 99'
    [[ "$(cat "$log")" == "$expected" ]] || fail "unexpected loopback reload sequence:" "$(cat "$log")"
}

@test "battery-care supports idempotent on/off/toggle/--sync actions" {
    setup_bin_env
    local state="$BATS_TEST_TMPDIR/enabled"
    local calls="$BATS_TEST_TMPDIR/busctl.log"
    printf 'false\n' >"$state"

    make_stub "$fakebin" upower 'echo "/org/freedesktop/UPower/devices/battery_BAT0"'
    make_stub "$fakebin" busctl <<'EOF'
if [[ "$1" == "get-property" ]]; then
    if [[ "$6" == "ChargeThresholdSupported" ]]; then
        echo "b true"
    else
        printf 'b %s\n' "$(cat "$STATE_FILE")"
    fi
elif [[ "$1" == "call" ]]; then
    printf '%s\n' "$8" >>"$CALLS_FILE"
    printf '%s\n' "$8" >"$STATE_FILE"
fi
EOF

    run_env STATE_FILE="$state" CALLS_FILE="$calls" "$REPO/home/.local/libexec/hal/battery-care" on
    assert_status 0
    [[ "$(cat "$rundir/battery_care")" == "on" ]] || fail "expected on marker"

    # Second 'on' is idempotent (no redundant busctl call).
    run_env STATE_FILE="$state" CALLS_FILE="$calls" "$REPO/home/.local/libexec/hal/battery-care" on
    assert_status 0
    [[ "$(wc -l <"$calls")" -eq 1 ]] || fail "expected single busctl call for repeated on:" "$(cat "$calls")"

    run_env STATE_FILE="$state" CALLS_FILE="$calls" "$REPO/home/.local/libexec/hal/battery-care" off
    assert_status 0
    [[ "$(cat "$rundir/battery_care")" == "off" ]] || fail "expected off marker"
}

@test "capture.sh sources cleanly without ui.sh" {
    local cfg="$BATS_TEST_TMPDIR/empty-cfg"
    mkdir -p "$cfg"
    run env XDG_CONFIG_HOME="$cfg" bash -c 'set -euo pipefail; source "$1/home/.local/lib/dotfiles/capture.sh"; echo "LEN=${#SLURP_ARGS[@]}"' _ "$REPO"
    assert_status 0
    [[ "$output" == "LEN=0" ]] || fail "expected empty SLURP_ARGS fallback:" "$output"
}

@test "pick_region --freeze waits for hyprpicker layer, keeps it alive on success, and kills it on cancel or restart" {
    need jq
    setup_bin_env
    local state="$BATS_TEST_TMPDIR/state"
    mkdir -p "$state"

    stub_hyprpicker "$state/picker_pids"
    make_stub "$fakebin" hyprctl <<'EOF'
case "$1" in
layers)
    n=0
    [[ -f "$STATE_DIR/layer_polls" ]] && n=$(<"$STATE_DIR/layer_polls")
    n=$((n + 1))
    printf '%d\n' "$n" >"$STATE_DIR/layer_polls"
    if ((n == 1)); then
        echo '{"eDP-1":{"levels":{"3":[]}}}'
    else
        echo '{"eDP-1":{"levels":{"3":[{"namespace":"hyprpicker"}]}}}'
    fi
    ;;
monitors | clients)
    echo '[]'
    ;;
esac
EOF
    make_stub "$fakebin" slurp <<'EOF'
n=0
[[ -f "$STATE_DIR/slurp_runs" ]] && n=$(<"$STATE_DIR/slurp_runs")
n=$((n + 1))
printf '%d\n' "$n" >"$STATE_DIR/slurp_runs"
printf '%s\n' "$(cat "$STATE_DIR/layer_polls" 2>/dev/null || echo 0)" >"$STATE_DIR/polls_before_slurp"
case "${FAKE_SLURP_MODE:-ok}" in
ok)
    echo "10,20 100x200"
    exit 0
    ;;
cancel)
    exit 1
    ;;
restart)
    if ((n == 1)); then
        exec sleep 30
    fi
    echo "30,40 200x150"
    exit 0
    ;;
esac
EOF

    # 1. Success: waits until hyprpicker layer maps and leaves hyprpicker alive for grim.
    run_env XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/empty-cfg" STATE_DIR="$state" FAKE_SLURP_MODE=ok \
        bash -c '
            set -euo pipefail
            source "$1/home/.local/lib/dotfiles/capture.sh"
            trap stop_picker EXIT
            pick_region --freeze
            pid="$HYPRPICKER_PID"
            echo "GEOM=$GEOM"
            echo "ALIVE=$(kill -0 "$pid" 2>/dev/null && echo yes || echo no)"
            stop_picker
            echo "AFTER_STOP=$(kill -0 "$pid" 2>/dev/null && echo alive || echo dead)"
            echo "CLEARED=${HYPRPICKER_PID:-empty}"
        ' _ "$REPO"
    assert_status 0
    [[ "$output" == *"GEOM=10,20 100x200"* ]] || fail "unexpected GEOM:" "$output"
    [[ "$output" == *"ALIVE=yes"* ]] || fail "hyprpicker should remain alive after pick_region --freeze succeeds:" "$output"
    [[ "$output" == *"AFTER_STOP=dead"* ]] || fail "stop_picker did not kill hyprpicker:" "$output"
    [[ "$output" == *"CLEARED=empty"* ]] || fail "stop_picker did not clear HYPRPICKER_PID:" "$output"
    [[ "$(<"$state/polls_before_slurp")" -ge 2 ]] || fail "slurp started before hyprpicker layer mapped"

    # 2. Cancel: kills hyprpicker and returns 1.
    rm -f "${state:?}"/*
    run_env XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/empty-cfg" STATE_DIR="$state" FAKE_SLURP_MODE=cancel \
        bash -c '
            set -euo pipefail
            source "$1/home/.local/lib/dotfiles/capture.sh"
            rc=0
            pick_region --freeze || rc=$?
            pid=$(tail -n 1 "$STATE_DIR/picker_pids")
            echo "RC=$rc"
            echo "PID_VAR=${HYPRPICKER_PID:-empty}"
            echo "PROC=$(kill -0 "$pid" 2>/dev/null && echo alive || echo dead)"
        ' _ "$REPO"
    assert_status 0
    [[ "$output" == *"RC=1"* ]] || fail "expected rc=1 on cancel:" "$output"
    [[ "$output" == *"PID_VAR=empty"* ]] || fail "HYPRPICKER_PID not cleared on cancel:" "$output"
    [[ "$output" == *"PROC=dead"* ]] || fail "hyprpicker survived cancel:" "$output"

    # 3. Layout restart: kills first hyprpicker before restarting, leaves second alive on pick.
    rm -f "${state:?}"/*
    run_env XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/empty-cfg" STATE_DIR="$state" FAKE_SLURP_MODE=restart \
        bash -c '
            set -euo pipefail
            source "$1/home/.local/lib/dotfiles/capture.sh"
            trap stop_picker EXIT
            _restart_on_layout() {
                if [[ ! -f "$STATE_DIR/restarted" ]]; then
                    : >"$STATE_DIR/restarted"
                    sleep 0.05
                    : >"$2"
                    kill "$1" 2>/dev/null || true
                fi
            }
            pick_region --freeze --windows
            p1=$(sed -n "1p" "$STATE_DIR/picker_pids")
            p2=$(sed -n "2p" "$STATE_DIR/picker_pids")
            echo "GEOM=$GEOM"
            echo "P1=$(kill -0 "$p1" 2>/dev/null && echo alive || echo dead)"
            echo "P2=$(kill -0 "$p2" 2>/dev/null && echo alive || echo dead)"
            echo "MATCH=$([[ "$HYPRPICKER_PID" == "$p2" ]] && echo yes || echo no)"
        ' _ "$REPO"
    assert_status 0
    [[ "$output" == *"GEOM=30,40 200x150"* ]] || fail "unexpected GEOM after restart:" "$output"
    [[ "$output" == *"P1=dead"* ]] || fail "first hyprpicker survived layout restart:" "$output"
    [[ "$output" == *"P2=alive"* ]] || fail "second hyprpicker should stay alive on success:" "$output"
    [[ "$output" == *"MATCH=yes"* ]] || fail "HYPRPICKER_PID did not track restarted hyprpicker:" "$output"
}

@test "screenshot region and ocr capture while frozen and unfreeze immediately after grim" {
    need jq
    setup_capture_env
    local log="$BATS_TEST_TMPDIR/events.log"
    local clip="$BATS_TEST_TMPDIR/clip.out"

    stub_hyprpicker "$rundir/test_picker.pid" ">"
    make_stub "$fakebin" hyprctl <<'EOF'
case "$1" in
layers) echo '{"eDP-1":{"levels":{"3":[{"namespace":"hyprpicker"}]}}}' ;;
*) echo '[]' ;;
esac
EOF
    stub_slurp
    make_stub "$fakebin" grim <<'EOF'
pid=$(<"$XDG_RUNTIME_DIR/test_picker.pid")
state=$(kill -0 "$pid" 2>/dev/null && echo alive || echo dead)
printf 'grim:%s\n' "$state" >>"$EVENT_LOG"
printf 'PNG' >"${@: -1}"
EOF
    make_stub "$fakebin" tesseract <<'EOF'
pid=$(<"$XDG_RUNTIME_DIR/test_picker.pid")
state=$(kill -0 "$pid" 2>/dev/null && echo alive || echo dead)
printf 'tesseract:%s\n' "$state" >>"$EVENT_LOG"
echo "hello frozen world"
EOF
    make_stub "$fakebin" wl-copy 'cat >"$CLIP_OUT"'
    make_stub "$fakebin" notify-send <<'EOF'
pid=$(<"$XDG_RUNTIME_DIR/test_picker.pid")
state=$(kill -0 "$pid" 2>/dev/null && echo alive || echo dead)
printf 'notify:%s\n' "$state" >>"$EVENT_LOG"
EOF
    make_stub "$fakebin" canberra-gtk-play 'exit 0'

    : >"$log"
    run_env XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/empty-cfg" EVENT_LOG="$log" CLIP_OUT="$clip" \
        "$REPO/home/.local/libexec/hal/screenshot" region
    assert_status 0
    [[ "$(cat "$log")" == $'grim:alive\nnotify:dead' ]] || fail "screenshot did not keep freeze across grim and release before notify:" "$(cat "$log")"

    : >"$log"
    : >"$clip"
    run_env XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/empty-cfg" EVENT_LOG="$log" CLIP_OUT="$clip" \
        "$REPO/home/.local/libexec/hal/ocr"
    assert_status 0
    [[ "$(cat "$log")" == $'grim:alive\ntesseract:dead\nnotify:dead' ]] || fail "ocr did not keep freeze across grim and release before tesseract:" "$(cat "$log")"
    [[ "$(cat "$clip")" == "hello frozen world" ]] || fail "ocr did not copy recognized text:" "$(cat "$clip")"
}

@test "timer stop closes notification even when unit deletes RING on SIGTERM" {
    setup_bin_env
    local calls="$BATS_TEST_TMPDIR/gdbus.log"
    printf '42\n' >"$rundir/timer-ring"

    # Simulate stop_loop deleting timer-ring upon SIGTERM.
    make_stub "$fakebin" systemctl 'rm -f "$XDG_RUNTIME_DIR/timer-ring"'
    make_stub "$fakebin" gdbus 'printf "%s\n" "$*" >"$CALLS_FILE"'

    run_env CALLS_FILE="$calls" "$REPO/home/.local/libexec/hal/timer" stop
    assert_status 0
    grep -q "CloseNotification 42" "$calls" || fail "timer stop missed CloseNotification 42:" "$(cat "$calls" 2>/dev/null || echo empty)"
}

@test "awake-toggle resets failed unit before starting" {
    setup_bin_env
    local log="$BATS_TEST_TMPDIR/cmds.log"

    make_stub "$fakebin" systemctl 'printf "systemctl %s\n" "$*" >>"$LOG_FILE"; [[ "$2" == "is-active" ]] && exit 3; exit 0'
    make_stub "$fakebin" systemd-run 'printf "systemd-run %s\n" "$*" >>"$LOG_FILE"'

    run_env LOG_FILE="$log" "$REPO/home/.local/libexec/hal/awake-toggle"
    assert_status 0
    grep -q "systemctl --user reset-failed awake-inhibit.service" "$log" || fail "missing reset-failed:" "$(cat "$log")"
}

@test "screenshot disables satty notifications and re-notifies with full-res file only when edited" {
    setup_capture_env
    local satty_log="$BATS_TEST_TMPDIR/satty.log"
    local notify_log="$BATS_TEST_TMPDIR/notify.log"
    local clip_log="$BATS_TEST_TMPDIR/clip.log"

    make_stub "$fakebin" canberra-gtk-play 'exit 0'
    make_stub "$fakebin" hyprctl 'echo "[]"'
    make_stub "$fakebin" grim 'printf "original-png" >"${@: -1}"'
    make_stub "$fakebin" wl-copy 'printf "%s\n" "$(cat)" >>"$CLIP_LOG"'
    make_stub "$fakebin" notify-send 'printf "%s\n" "$*" >>"$NOTIFY_LOG"; [[ "$*" == *"Captured"* ]] && echo "edit"; exit 0'
    make_stub "$fakebin" satty <<'EOF'
printf '%s\n' "$*" >>"$SATTY_LOG"
out=""
while (($#)); do
    if [[ "$1" == "--output-filename" ]]; then
        out="$2"
        shift
    fi
    shift
done
if [[ "${FAKE_EDIT:-0}" == "1" && -n "$out" ]]; then
    printf 'edited-png' >"$out"
fi
EOF

    # 1. Edited in satty: disables satty notifications, re-copies edited PNG, sends full-res Edited notification.
    : >"$satty_log"
    : >"$notify_log"
    : >"$clip_log"
    run_env SATTY_LOG="$satty_log" NOTIFY_LOG="$notify_log" CLIP_LOG="$clip_log" FAKE_EDIT=1 \
        "$REPO/home/.local/libexec/hal/screenshot" fullscreen
    assert_status 0

    local saved_file
    saved_file=$(ls "$fakehome/Pictures/Screenshots/"*.png)
    grep -q -- "--disable-notifications" "$satty_log" || fail "satty missing --disable-notifications:" "$(cat "$satty_log")"
    grep -q -- "--copy-command wl-copy" "$satty_log" || fail "satty missing --copy-command wl-copy:" "$(cat "$satty_log")"
    grep -q -- "--filename $saved_file --output-filename $saved_file" "$satty_log" || fail "unexpected satty args:" "$(cat "$satty_log")"
    [[ "$(wc -l <"$notify_log")" -eq 2 ]] || fail "expected 2 notifications (Captured + Edited):" "$(cat "$notify_log")"
    grep -q -- "--app-name Screenshot Edited -i $saved_file Saved and copied to the clipboard" "$notify_log" \
        || fail "missing full-res Edited notification:" "$(cat "$notify_log")"
    [[ "$(cat "$clip_log")" == $'original-png\nedited-png' ]] || fail "expected edited PNG re-copied to clipboard:" "$(cat "$clip_log")"

    # 2. Cancelled / closed without saving: no Edited notification and no second clipboard copy.
    : >"$satty_log"
    : >"$notify_log"
    : >"$clip_log"
    run_env SATTY_LOG="$satty_log" NOTIFY_LOG="$notify_log" CLIP_LOG="$clip_log" FAKE_EDIT=0 \
        "$REPO/home/.local/libexec/hal/screenshot" fullscreen
    assert_status 0
    [[ "$(wc -l <"$notify_log")" -eq 1 ]] || fail "unexpected Edited notification on unchanged file:" "$(cat "$notify_log")"
    [[ "$(cat "$clip_log")" == "original-png" ]] || fail "unexpected second wl-copy on unchanged file:" "$(cat "$clip_log")"
}

@test "dictation ignores stale watcher --pid stop/cancel for a newer recording" {
    setup_capture_env

    sleep 30 >/dev/null 2>&1 3>&- &
    local new_pid=$!
    printf '%s\n' "$new_pid" >"$rundir/dictation.pid"
    printf 'recording\n' >"$rundir/dictation"

    # A stale watcher firing stop/cancel for an old PID must leave the newer recording untouched.
    run_env "$REPO/home/.local/libexec/hal/dictation" cancel --pid 999999
    assert_status 0
    kill -0 "$new_pid" 2>/dev/null || fail "stale cancel --pid killed newer recording"
    [[ "$(cat "$rundir/dictation.pid")" == "$new_pid" ]] || fail "stale cancel --pid removed newer PID file"
    [[ ! -e "$rundir/dictation_cancelled" ]] || fail "stale cancel --pid wrote CANCELLED marker"

    run_env "$REPO/home/.local/libexec/hal/dictation" stop --pid 999999
    assert_status 0
    kill -0 "$new_pid" 2>/dev/null || fail "stale stop --pid killed newer recording"
    kill "$new_pid" 2>/dev/null || true
    wait "$new_pid" 2>/dev/null || true
}

@test "record-screen serializes concurrent stop calls and claims REC_PID_FILE once" {
    setup_capture_env
    local notify_log="$BATS_TEST_TMPDIR/notify.log"
    printf 'mp4-data' >"$BATS_TEST_TMPDIR/clip.mp4"

    make_stub "$fakebin" canberra-gtk-play 'exit 0'
    make_stub "$fakebin" pkill 'exit 1'
    make_stub "$fakebin" pgrep 'exit 1'
    make_stub "$fakebin" notify-send 'printf "%s\n" "$*" >>"$NOTIFY_LOG"'

    sleep 30 >/dev/null 2>&1 3>&- &
    local fake_rec=$!
    printf '%s\n' "$fake_rec" >"$rundir/recording.pid"
    printf '%s\n' "$BATS_TEST_TMPDIR/clip.mp4" >"$rundir/recording_status"

    # Fire two concurrent stop calls: atomic REC_PID_FILE claim + flock must notify exactly once.
    env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" \
        XDG_RUNTIME_DIR="$rundir" NOTIFY_LOG="$notify_log" \
        "$REPO/home/.local/libexec/hal/record-screen" stop &
    local s1=$!
    env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" \
        XDG_RUNTIME_DIR="$rundir" NOTIFY_LOG="$notify_log" \
        "$REPO/home/.local/libexec/hal/record-screen" stop &
    local s2=$!
    wait "$s1" "$s2"
    kill "$fake_rec" 2>/dev/null || true
    wait "$fake_rec" 2>/dev/null || true

    [[ "$(wc -l <"$notify_log")" -eq 1 ]] || fail "expected exactly 1 saved notification across concurrent stops:" "$(cat "$notify_log")"
}

@test "record-screen converts region geometry and handles portal cancel vs failure cleanly" {
    setup_capture_env
    local notify_log="$BATS_TEST_TMPDIR/notify.log"

    make_stub "$fakebin" canberra-gtk-play 'exit 0'
    make_stub "$fakebin" pgrep 'exit 1'
    make_stub "$fakebin" pactl 'exit 1'
    make_stub "$fakebin" notify-send 'printf "%s\n" "$*" >>"$NOTIFY_LOG"'
    make_stub "$fakebin" gpu-screen-recorder <<'EOF'
if [[ "${FAKE_GSR_MODE:-}" == cancel ]]; then
    echo "gsr_capture_portal_setup: desktop portal capture failed. It seems like desktop portal capture was canceled by the user." >&2
    exit 1
fi
echo "gsr error: encoder init failed" >&2
exit 1
EOF

    run_env bash -c '
            set -euo pipefail
            source "$1/home/.local/libexec/hal/record-screen"
            echo "to_gsr=$(geom_to_gsr_region "100,200 640x360")"
            echo "from_gsr=$(parse_gsr_region "640x360+100+200")"
            echo "neg=$(parse_gsr_region "800x600+-100+50")"
            ! parse_gsr_region "0x360+0+0" && echo "zero_rejected=yes"
            ! parse_gsr_region "bad" && echo "bad_rejected=yes"
        ' _ "$REPO"
    assert_status 0
    [[ "$output" == *"to_gsr=640x360+100+200"* ]] || fail "geom_to_gsr_region mismatch:" "$output"
    [[ "$output" == *"from_gsr=100,200 640x360"* ]] || fail "parse_gsr_region mismatch:" "$output"
    [[ "$output" == *"neg=-100,50 800x600"* ]] || fail "negative offset parse failed:" "$output"
    [[ "$output" == *"zero_rejected=yes"* ]] || fail "zero-dimension region was accepted:" "$output"
    [[ "$output" == *"bad_rejected=yes"* ]] || fail "malformed region was accepted:" "$output"

    run_env NOTIFY_LOG="$notify_log" FAKE_GSR_MODE=cancel \
        "$REPO/home/.local/libexec/hal/record-screen" --custom --no-audio --no-delay
    assert_status 0
    [[ ! -s "$notify_log" ]] || fail "portal cancel should not notify error:" "$(cat "$notify_log")"

    run_env NOTIFY_LOG="$notify_log" FAKE_GSR_MODE=fail \
        "$REPO/home/.local/libexec/hal/record-screen" --custom --no-audio --no-delay
    assert_status 1
    grep -q "encoder init failed" "$notify_log" || fail "portal failure did not surface log error:" "$(cat "$notify_log")"
}

@test "timer serializes concurrent starts and screenshot/ocr share slurp.lock" {
    setup_capture_env
    local log="$BATS_TEST_TMPDIR/timer.log"

    make_stub "$fakebin" systemctl 'sleep 0.05; exit 0'
    make_stub "$fakebin" systemd-run 'printf "%s\n" "$*" >>"$TIMER_LOG"'
    stub_slurp 'printf "slurp-ran\n" >>"$TIMER_LOG"; exit 1'

    # Concurrent timer invocations serialize cleanly without failing or corrupting $STATE.
    env PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" TIMER_LOG="$log" \
        "$REPO/home/.local/libexec/hal/timer" 10s &
    local t1=$!
    env PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" TIMER_LOG="$log" \
        "$REPO/home/.local/libexec/hal/timer" 20s &
    local t2=$!
    wait "$t1" "$t2"
    [[ "$(wc -l <"$log")" -eq 2 ]] || fail "expected both serialized timer starts logged:" "$(cat "$log")"
    [[ -s "$rundir/timer" ]] || fail "missing timer state file"

    # Holding slurp.lock prevents ocr from launching a second overlapping slurp overlay.
    : >"$log"
    (
        exec 200>"$rundir/slurp.lock"
        flock -x 200
        env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_RUNTIME_DIR="$rundir" TIMER_LOG="$log" \
            "$REPO/home/.local/libexec/hal/ocr"
    )
    [[ ! -s "$log" ]] || fail "ocr ran slurp while slurp.lock was held:" "$(cat "$log")"
}

@test "hal update --self fast-forwards origin/main, rolls back on stow conflict, and guards dev state" {
    need stow
    local origin="$BATS_TEST_TMPDIR/origin.git"
    local work="$BATS_TEST_TMPDIR/work"
    local live="$BATS_TEST_TMPDIR/live"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local calls="$BATS_TEST_TMPDIR/calls.log"
    mkdir -p "$fakehome" "$fakebin" "$BATS_TEST_TMPDIR/run"
    : >"$calls"

    run_self() {
        (cd "$BATS_TEST_TMPDIR" && env PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" \
            XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run" XDG_STATE_HOME="$BATS_TEST_TMPDIR/state" XDG_DATA_HOME="$fakehome/.local/share" \
            HYPRLAND_INSTANCE_SIGNATURE="test-sig" "$fakehome/.local/bin/hal" update --self)
    }

    git init --bare --initial-branch=main "$origin" >/dev/null
    git clone -q "$origin" "$work"
    git -C "$work" config user.email "test@example.com"
    git -C "$work" config user.name "Test"
    git -C "$work" config core.hooksPath /dev/null
    mkdir -p "$work/home/.local/bin" "$work/home/.local/lib/dotfiles" "$work/home/.local/libexec/hal" \
        "$work/home/.config/hypr" "$work/home/.config/quickshell"
    printf '0.3.0\n' >"$work/VERSION"
    printf 'pkg-a\n' >"$work/packages.txt"
    cp "$REPO/.stowrc" "$work/.stowrc"
    cp "$REPO/home/.local/bin/hal" "$work/home/.local/bin/hal"
    cp "$REPO/home/.local/lib/dotfiles/"{common,tasks,hal-update}.sh "$work/home/.local/lib/dotfiles/"
    cp "$REPO/home/.local/libexec/hal/sysupdate" "$work/home/.local/libexec/hal/sysupdate"
    printf '#!/usr/bin/env bash\nprintf "install.sh %%s\\n" "$*" >>"%s"\n' "$calls" >"$work/install.sh"
    chmod +x "$work/install.sh" "$work/home/.local/bin/hal" "$work/home/.local/libexec/hal/sysupdate"
    git -C "$work" add -A && git -C "$work" commit -q -m "hal: initial" && git -C "$work" push -q -u origin main

    git clone -q "$origin" "$live"
    git -C "$live" config user.email "test@example.com"
    git -C "$live" config user.name "Test"
    git -C "$live" config core.hooksPath /dev/null
    (cd "$live" && stow --target "$fakehome" home)

    mkdir -p "$fakehome/.local/share/hal/dictation-venv/bin"
    printf '#!/usr/bin/env bash\nexit 0\n' >"$fakehome/.local/share/hal/dictation-venv/bin/python"
    chmod +x "$fakehome/.local/share/hal/dictation-venv/bin/python"

    make_stub "$fakebin" sudo '[[ "$1" == "-n" ]] && shift; [[ "$1" == "true" ]] && exit 0; [[ "$1" == "env" ]] && shift; while [[ "${1:-}" == *=* ]]; do export "$1"; shift; done; exec "$@"'
    make_stub "$fakebin" pacman '[[ "$1" == "-T" ]] && exit 0; exit 1'
    make_stub "$fakebin" hyprctl "[[ \"\$1\" == \"reload\" ]] && printf 'hyprctl reload\n' >>\"$calls\"; exit 0"
    make_stub "$fakebin" systemctl "[[ \"\$*\" == *\"restart quickshell.service\"* ]] && printf 'restart quickshell\n' >>\"$calls\"; exit 0"

    # 1. Up to date.
    run run_self
    assert_status 0
    [[ "$output" == *"Up to date (v0.3.0)"* ]] || fail "expected up to date:" "$output"

    # 2. Fast-forwards, restows via repo .stowrc, syncs system.sh, reloads Hyprland & Quickshell.
    printf '0.3.1\n' >"$work/VERSION"
    printf 'pkg-b\n' >>"$work/packages.txt"
    printf '# new\n' >"$work/home/.config/hypr/extra.conf"
    printf '// new\n' >"$work/home/.config/quickshell/extra.qml"
    printf '# ignored\n' >"$work/home/README.md"
    git -C "$work" add -A && git -C "$work" commit -q -m "hal: bump to 0.3.1" && git -C "$work" push -q origin main

    run run_self
    assert_status 0
    [[ "$output" == *"v0.3.0 → v0.3.1 (1 commit)"* ]] || fail "missing version summary:" "$output"
    [[ -L "$fakehome/.config/hypr/extra.conf" ]] || fail "new file not restowed"
    [[ ! -e "$fakehome/README.md" ]] || fail ".stowrc ignored"
    grep -q "install.sh --system --account .* --no-upgrade$" "$calls" || fail "install.sh --system skipped"
    ! grep -q -- "--autologin\|--no-autologin" "$calls" || fail "unexpected autologin flag in hal update:" "$(cat "$calls")"
    grep -q "hyprctl reload" "$calls" || fail "hyprctl reload skipped"
    grep -q "restart quickshell" "$calls" || fail "quickshell restart skipped"

    # 2b. Dictation update and legacy parakeet migration trigger install.sh --only dictation.
    make_stub "$fakebin" uv 'exit 0'
    rm -f "$fakehome/.local/share/hal/dictation-venv/bin/python"
    mkdir -p "$fakehome/.local/share/parakeet"
    run run_self
    assert_status 0
    grep -q "install.sh --only dictation" "$calls" || fail "legacy parakeet migration skipped"
    rm -rf "$fakehome/.local/share/parakeet"
    printf '#!/usr/bin/env bash\nexit 0\n' >"$fakehome/.local/share/hal/dictation-venv/bin/python"
    chmod +x "$fakehome/.local/share/hal/dictation-venv/bin/python"

    # 3. Stow conflict fails loudly AND rolls back HEAD so retry succeeds once conflict is cleared.
    local before_conflict
    before_conflict=$(git -C "$live" rev-parse HEAD)
    printf '# conflict\n' >"$work/home/.config/hypr/conflict.conf"
    git -C "$work" add -A && git -C "$work" commit -q -m "hal: add conflict target" && git -C "$work" push -q origin main
    printf '# user file\n' >"$fakehome/.config/hypr/conflict.conf"

    run run_self
    assert_status 1
    [[ "$output" == *"stow conflict"* ]] || fail "expected stow conflict:" "$output"
    [[ "$(git -C "$live" rev-parse HEAD)" == "$before_conflict" ]] || fail "HEAD was not rolled back on stow conflict"

    rm -f "$fakehome/.config/hypr/conflict.conf"
    run run_self
    assert_status 0
    [[ -L "$fakehome/.config/hypr/conflict.conf" ]] || fail "retry after clearing conflict did not restow"

    # 3b. Restow preserves existing symlink inodes (never unlinks live files) and prunes removed links.
    local keep_inode
    keep_inode=$(stat -c '%i' "$fakehome/.config/hypr/extra.conf")
    rm -f "$work/home/.config/hypr/conflict.conf"
    printf '// added2\n' >"$work/home/.config/quickshell/added2.qml"
    git -C "$work" add -A && git -C "$work" commit -q -m "hal: remove conflict.conf and add added2" && git -C "$work" push -q origin main

    local lockdir="$BATS_TEST_TMPDIR/run-locked"
    mkdir -p "$lockdir"
    printf '1\n' >"$lockdir/quickshell-locked"
    : >"$calls"
    run env XDG_RUNTIME_DIR="$lockdir" PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" \
        XDG_CONFIG_HOME="$fakehome/.config" XDG_STATE_HOME="$BATS_TEST_TMPDIR/state" \
        XDG_DATA_HOME="$fakehome/.local/share" HYPRLAND_INSTANCE_SIGNATURE="test-sig" \
        "$fakehome/.local/bin/hal" update --self
    assert_status 0
    [[ "$(stat -c '%i' "$fakehome/.config/hypr/extra.conf")" == "$keep_inode" ]] || fail "live symlink was unlinked and recreated during restow"
    [[ ! -e "$fakehome/.config/hypr/conflict.conf" && ! -L "$fakehome/.config/hypr/conflict.conf" ]] || fail "removed file symlink was not pruned"
    [[ -L "$fakehome/.config/quickshell/added2.qml" ]] || fail "new file was not linked"
    ! grep -q "hyprctl reload" "$calls" || fail "hyprctl reload ran while session was locked"
    ! grep -q "restart quickshell" "$calls" || fail "quickshell restart ran while session was locked"
    [[ "$output" == *"session is locked"* ]] || fail "expected locked-session warning:" "$output"

    # 4. Dirty tree, feature branch, and diverged main skip cleanly.
    printf 'dirty\n' >>"$live/packages.txt"
    run run_self
    assert_status 0
    [[ "$output" == *"dirty working tree (skipped)"* ]] || fail "dirty tree not skipped:" "$output"
    git -C "$live" checkout -- packages.txt

    git -C "$live" checkout -q -b feat/dev-test
    run run_self
    assert_status 0
    [[ "$output" == *"on feat/dev-test (skipped)"* ]] || fail "feature branch not skipped:" "$output"
    git -C "$live" checkout -q main

    printf 'local\n' >>"$live/packages.txt" && git -C "$live" commit -q -am "hal: local"
    printf 'upstream\n' >>"$work/VERSION" && git -C "$work" commit -q -am "hal: upstream" && git -C "$work" push -q origin main
    run run_self
    assert_status 0
    [[ "$output" == *"local main diverged (skipped)"* ]] || fail "diverged main not skipped:" "$output"
}

@test "record-screen passes -w WxH+X+Y and -k h264 to gpu-screen-recorder" {
    setup_capture_env
    local args_log="$BATS_TEST_TMPDIR/gsr.args"
    mkdir -p "$fakehome/Videos/Recordings"

    make_stub "$fakebin" gpu-screen-recorder <<EOF
printf '%s\n' "\$*" >"$args_log"
exec sleep 10 </dev/null >/dev/null 2>&1 3>&-
EOF
    make_stub "$fakebin" gsr-cli 'exit 0'
    make_stub "$fakebin" pactl 'exit 1'
    make_stub "$fakebin" notify-send 'exit 0'

    run_env "$REPO/home/.local/libexec/hal/record-screen" --region=640x360+100+200 --no-delay --no-audio
    assert_status 0
    if [[ -f "$rundir/recording.pid" ]]; then
        local rec_pid
        rec_pid="$(<"$rundir/recording.pid")"
        rm -f "$rundir/recording.pid"
        kill "$rec_pid" 2>/dev/null || true
    fi

    local recorded
    recorded=$(<"$args_log")
    [[ "$recorded" == *"-w 640x360+100+200"* ]] || fail "missing -w WxH+X+Y spec:" "$recorded"
    [[ "$recorded" == *"-k h264"* ]] || fail "missing -k h264:" "$recorded"
}

@test "sysupdate step_pacman diagnoses stale db.lck without running pacman" {
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local lockfile="$BATS_TEST_TMPDIR/db.lck"
    local called="$BATS_TEST_TMPDIR/sudo.called"
    mkdir -p "$fakebin"
    : >"$lockfile"
    make_stub "$fakebin" sudo "touch \"$called\"; exit 0"
    make_stub "$fakebin" pgrep 'exit 1'

    run env PATH="$fakebin:/usr/bin:/bin" PACMAN_DB_LOCK="$lockfile" \
        XDG_STATE_HOME="$BATS_TEST_TMPDIR/state" bash -c '
            source "'"$REPO"'/home/.local/lib/dotfiles/common.sh"
            source "'"$REPO"'/home/.local/lib/dotfiles/tasks.sh"
            eval "$(sed -n "/^step_pacman()/,/^}/p" "'"$REPO"'/home/.local/libexec/hal/sysupdate")"
            step_pacman
        '
    assert_status 1
    [[ "$output" == *"stale pacman lock ($lockfile)"* ]] || fail "expected stale lock diagnosis:" "$output"
    [[ "$output" == *"sudo rm $lockfile"* ]] || fail "expected recovery command:" "$output"
    [[ ! -e "$called" ]] || fail "sudo pacman should not be invoked when lock exists"
}

@test "dictation stop cleans up transcribing state and temp wav files on exit" {
    setup_capture_env
    local hypr_log="$BATS_TEST_TMPDIR/hypr.log"
    local clip_log="$BATS_TEST_TMPDIR/clip.log"
    local venv_bin="$fakehome/.local/share/hal/dictation-venv/bin"
    mkdir -p "$fakehome/.local/libexec/hal" "$venv_bin"
    cp "$REPO/home/.local/libexec/hal/dictation" "$fakehome/.local/libexec/hal/dictation"
    chmod +x "$fakehome/.local/libexec/hal/dictation"

    # Fake dictation venv python: fail `ask` (daemon absent) and succeed on `transcribe` fallback.
    make_stub "$venv_bin" python '
        if [[ "${3:-}" == "transcribe" ]]; then
            echo "hello world"
            exit 0
        fi
        exit 1
    '
    make_stub "$fakebin" sox 'cp "$1" "$6"'
    make_stub "$fakebin" hyprctl "printf '%s\n' \"\$*\" >>\"$hypr_log\""
    make_stub "$fakehome/.local/libexec/hal" clipboard "cat >\"$clip_log\""
    : >"$fakehome/.local/lib/dotfiles/dictation-model.py"

    # Seed a recording state + >=8KB audio file, then run `dictation stop` (second Super+D press).
    printf 'recording\n' >"$rundir/dictation"
    printf '1 0.5\n' >"$rundir/dictation_bands"
    dd if=/dev/zero of="$rundir/dictation_raw.wav" bs=1024 count=10 2>/dev/null

    run env HOME="$fakehome" PATH="$fakebin:/usr/bin:/bin" XDG_RUNTIME_DIR="$rundir" \
        XDG_DATA_HOME="$fakehome/.local/share" \
        "$fakehome/.local/libexec/hal/dictation" stop
    assert_status 0
    [[ ! -e "$rundir/dictation" ]] || fail "transcribing state marker was left behind"
    [[ ! -e "$rundir/dictation_bands" ]] || fail "dictation_bands was left behind"
    [[ -z "$(find "$rundir" -name 'dictation_*.wav')" ]] || fail "temp wav files were left behind"
    [[ "$(cat "$clip_log")" == "hello world " ]] || fail "unexpected transcribed output:" "$(cat "$clip_log")"
    grep -q "dictation_cancel(false)" "$hypr_log" || fail "esc_cancels false was not called"
}

@test "hal_swap_home pauses Hyprland autoreload before swapping checkouts and rolls back on conflict" {
    need stow
    local repo_a="$BATS_TEST_TMPDIR/repo_a"
    local repo_b="$BATS_TEST_TMPDIR/repo_b"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local calls="$BATS_TEST_TMPDIR/calls.log"
    mkdir -p "$fakehome" "$fakebin"
    : >"$calls"

    for r in "$repo_a" "$repo_b"; do
        mkdir -p "$r/.git" "$r/home/.local/bin" "$r/home/.config/hypr"
        cp "$REPO/.stowrc" "$r/.stowrc"
        printf '#!/usr/bin/env bash\n' >"$r/home/.local/bin/hal"
        chmod +x "$r/home/.local/bin/hal"
        printf -- '-- %s\n' "$(basename "$r")" >"$r/home/.config/hypr/hyprland.lua"
    done
    stow --target "$fakehome" -d "$repo_a" home

    make_stub "$fakebin" hyprctl "printf 'hyprctl %s\n' \"\$*\" >>\"$calls\"; exit 0"

    # 1. Clean swap A -> B pauses Hyprland autoreload and links B's hyprland.lua.
    run env PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" \
        HYPRLAND_INSTANCE_SIGNATURE="test-sig" \
        bash -c 'set -euo pipefail; source "$1/home/.local/lib/dotfiles/hal-update.sh"; hal_swap_home "$2"' _ "$REPO" "$repo_b"
    assert_status 0
    [[ "$(readlink -f "$fakehome/.config/hypr/hyprland.lua")" == "$repo_b/home/.config/hypr/hyprland.lua" ]] || fail "did not swap to repo_b"
    grep -q "disable_autoreload = true" "$calls" || fail "did not pause Hyprland autoreload before swap"
    grep -q "disable_autoreload = false" "$calls" || fail "did not restore Hyprland autoreload after swap"

    # 2. Conflict in repo_a rolls back cleanly to repo_b so hyprland.lua is never left unlinked.
    printf '# conflict\n' >"$repo_a/home/.config/hypr/conflict.conf"
    printf '# existing\n' >"$fakehome/.config/hypr/conflict.conf"
    : >"$calls"
    run env PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" \
        HYPRLAND_INSTANCE_SIGNATURE="test-sig" \
        bash -c 'set -euo pipefail; source "$1/home/.local/lib/dotfiles/hal-update.sh"; hal_swap_home "$2"' _ "$REPO" "$repo_a"
    assert_status 1
    [[ "$(readlink -f "$fakehome/.config/hypr/hyprland.lua")" == "$repo_b/home/.config/hypr/hyprland.lua" ]] || fail "did not roll back hyprland.lua to repo_b"
    grep -q "hyprctl reload" "$calls" || fail "did not reload Hyprland on rollback"
}

@test "hypridle suspend guard skips suspend under sleep block inhibitor and suspends otherwise" {
    local cmd fakebin log
    cmd="$(sed -n 's/^\$suspend_if_allowed = //p' "$REPO/home/.config/hypr/hypridle.conf")"
    [[ -n "$cmd" ]] || fail "missing \$suspend_if_allowed in hypridle.conf"

    fakebin="$BATS_TEST_TMPDIR/bin"
    log="$BATS_TEST_TMPDIR/systemctl.log"
    mkdir -p "$fakebin"
    make_stub "$fakebin" busctl 'printf '\''s "%s"\n'\'' "${FAKE_BLOCK_INHIBITED:-}"'
    make_stub "$fakebin" systemctl "printf '%s\n' \"\$*\" >>\"$log\""

    # 1. Active sleep block inhibitor (e.g. T3 Code or hal run): skips systemctl suspend cleanly.
    : >"$log"
    run env PATH="$fakebin:/usr/bin:/bin" FAKE_BLOCK_INHIBITED="sleep:idle:handle-lid-switch" sh -c "$cmd"
    assert_status 0
    [[ ! -s "$log" ]] || fail "suspended despite active sleep block inhibitor: $(cat "$log")"

    # 2. Only idle inhibitor (no sleep block): suspends normally.
    : >"$log"
    run env PATH="$fakebin:/usr/bin:/bin" FAKE_BLOCK_INHIBITED="idle:handle-lid-switch" sh -c "$cmd"
    assert_status 0
    grep -qx "suspend" "$log" || fail "did not suspend when only idle was inhibited"

    # 3. No inhibitors: suspends normally.
    : >"$log"
    run env PATH="$fakebin:/usr/bin:/bin" FAKE_BLOCK_INHIBITED="" sh -c "$cmd"
    assert_status 0
    grep -qx "suspend" "$log" || fail "did not suspend when no block inhibitor was active"
}

@test "sysupdate preserves pacman failure exit code and tasks.sh keeps named rc files" {
    local fakebin fakehome
    fakebin="$BATS_TEST_TMPDIR/bin"
    fakehome="$BATS_TEST_TMPDIR/home"
    mkdir -p "$fakebin" "$fakehome/.local/state/sysupdate" "$fakehome/.config"
    make_stub "$fakebin" sudo 'echo "target not found: bogus"; exit 7'
    make_stub "$fakebin" notify-send 'exit 0'
    make_stub "$fakebin" flatpak 'echo "flatpak error detail"; exit 3'
    make_stub "$fakebin" fwupdmgr 'exit 2'
    make_stub "$fakebin" uv 'exit 0'
    make_stub "$fakebin" tldr 'exit 0'

    run env PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" \
        XDG_CONFIG_HOME="$fakehome/.config" XDG_STATE_HOME="$fakehome/.local/state" \
        PACMAN_DB_LOCK="$BATS_TEST_TMPDIR/nonexistent.lck" \
        PACMAN_LOG="$BATS_TEST_TMPDIR/nonexistent.log" \
        "$REPO/home/.local/libexec/hal/sysupdate"
    assert_status 7
    grep -q "flatpak error detail" "$fakehome/.local/state/sysupdate/last.log" \
        || fail "flatpak failure output was swallowed in sysupdate log"
}

@test "record-screen tolerates empty ui.json and empty prefs.json under set -e" {
    local fakehome lib="$BATS_TEST_TMPDIR/record-screen-lib.sh"
    fakehome="$BATS_TEST_TMPDIR/home"
    mkdir -p "$fakehome/.config/quickshell" "$fakehome/run" "$fakehome/.local"
    ln -s "$REPO/home/.local/lib" "$fakehome/.local/lib"
    : >"$fakehome/.config/quickshell/ui.json"
    : >"$fakehome/.config/quickshell/prefs.json"
    sed '/^case /,$d' "$REPO/home/.local/libexec/hal/record-screen" >"$lib"

    run env HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" XDG_RUNTIME_DIR="$fakehome/run" \
        bash -c '
            set -euo pipefail
            source "$1"
            CAM_X="" CAM_Y="" CAM_W="" CAM_H=""
            read_cam_prefs
            printf "%s %s\n" "$BORDER_SIZE" "$BAR_OFFSET"
        ' _ "$lib"
    assert_status 0
    [[ "$output" == "2 34" ]] || fail "unexpected defaults on empty ui.json: $output"
}

@test "apply-apps swap closes only the windows of quick apps whose launch command changed" {
    local fakebin="$BATS_TEST_TMPDIR/bin" calls="$BATS_TEST_TMPDIR/calls"
    mkdir -p "$fakebin"
    printf '[{"address":"0xa","workspace":{"name":"special:files"}},{"address":"0xb","workspace":{"name":"special:notes"}},{"address":"0xc","workspace":{"name":"special:mail"}}]' >"$BATS_TEST_TMPDIR/clients.json"
    cat >"$fakebin/hyprctl" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == clients ]]; then cat "$BATS_TEST_TMPDIR/clients.json"; exit 0; fi
echo "\$*" >>"$calls"
echo '[]' >"$BATS_TEST_TMPDIR/clients.json"
STUB
    chmod +x "$fakebin/hyprctl"
    run env PATH="$fakebin:$PATH" python3 -c '
import importlib.machinery, importlib.util, sys
path = sys.argv[1] + "/home/.local/libexec/hal/apply-apps"
loader = importlib.machinery.SourceFileLoader("apply_apps", path)
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("apply_apps", loader))
loader.exec_module(mod)
choices = {"special": [
    {"name": "files", "key": "F", "title": "Files", "app": "Yazi", "exec": "yazi-new"},
    {"name": "notes", "key": "N", "title": "Notes", "app": "Notes", "exec": "notes-same"},
]}
mod.swap(choices, {"files": "nautilus-old", "notes": "notes-same", "mail": "gmail"})
' "$REPO"
    assert_status 0
    grep -q 0xa "$calls" || fail "window of the swapped app stayed open"
    grep -q 0xc "$calls" || fail "window of the removed app stayed open"
    ! grep -q 0xb "$calls" || fail "window of an unchanged app was closed"
}

@test "install.sh gates NVIDIA and AMD /etc configs on detected PCI GPU vendor" {
    local pci="$BATS_TEST_TMPDIR/pci"
    mkdir -p "$pci/0000:00:02.0" "$pci/0000:01:00.1"
    printf '0x030000\n' >"$pci/0000:00:02.0/class"
    printf '0x8086\n' >"$pci/0000:00:02.0/vendor"
    # Non-display PCI audio device with AMD vendor must not count as an AMD GPU.
    printf '0x040300\n' >"$pci/0000:01:00.1/class"
    printf '0x1002\n' >"$pci/0000:01:00.1/vendor"

    run env PCI_DEVICES_DIR="$pci" bash -c '
        set -euo pipefail
        eval "$(sed -n "/^has_gpu_vendor()/,/^}/p" "$1/install.sh")"
        eval "$(sed -n "/^should_install_etc()/,/^}/p" "$1/install.sh")"
        ! has_gpu_vendor 0x10de && ! has_gpu_vendor 0x1002 && has_gpu_vendor 0x8086
        ! should_install_etc etc/modprobe.d/nvidia-display-sync.conf 0 0
        ! should_install_etc etc/nvidia-clock-floor.sh 0 0
        ! should_install_etc etc/systemd/system/nvidia-clock-floor.service 0 0
        ! should_install_etc etc/udev/rules.d/90-nvidia-clock-floor.rules 0 0
        ! should_install_etc etc/systemd/system/suspend-settle.service 0 0
        ! should_install_etc etc/udev/rules.d/70-gpu-boost.rules 0 0
        should_install_etc etc/sysctl.d/99-zram.conf 0 0
        should_install_etc etc/modprobe.d/nvidia-display-sync.conf 1 0
        should_install_etc etc/systemd/system/suspend-settle.service 1 0
        ! should_install_etc etc/udev/rules.d/70-gpu-boost.rules 1 0
        should_install_etc etc/udev/rules.d/70-gpu-boost.rules 0 1
        ! should_install_etc etc/systemd/system/suspend-settle.service 0 1
        echo ok
    ' _ "$REPO"
    assert_status 0
    [[ "$output" == "ok" ]] || fail "unexpected output: $output"
}

@test "install.sh defaults to opt-in --dotfiles and --autologin and rejects legacy opt-out flags" {
    # 1. --help documents opt-in flags and drops legacy opt-out flags.
    run "$REPO/install.sh" --help
    assert_status 0
    [[ "$output" == *"--dotfiles"* && "$output" == *"--autologin"* ]] || fail "missing opt-in flags in --help:" "$output"
    [[ "$output" != *"--no-dotfiles"* && "$output" != *"--no-autologin"* ]] || fail "legacy opt-out flags remain in --help:" "$output"

    # 2. Legacy opt-out flags fail with status 2 (no backward-compat shims).
    run "$REPO/install.sh" --no-dotfiles
    assert_status 2
    run "$REPO/install.sh" --no-autologin
    assert_status 2

    # 3. Defaults keep DOTFILES=0 and AUTOLOGIN=0; --dotfiles and --only dotfiles opt into .files.
    local fakehome="$BATS_TEST_TMPDIR/home" fakebin="$BATS_TEST_TMPDIR/bin"
    local sysroot="$BATS_TEST_TMPDIR/sysroot" calls="$BATS_TEST_TMPDIR/calls"
    mkdir -p "$fakehome/.files" "$fakebin" "$sysroot"
    printf '#!/usr/bin/env bash\nprintf "ran\\n" >"%s"\n' "$fakehome/dotfiles-ran" >"$fakehome/.files/install.sh"
    chmod +x "$fakehome/.files/install.sh"
    make_stub "$fakebin" git 'echo "unexpected git call: $*" >&2; exit 99'

    run env HOME="$fakehome" PATH="$fakebin:/usr/bin:/bin" bash -c '
        set -euo pipefail
        source "$1/install.sh"
        [[ "$DOTFILES" -eq 0 && "$AUTOLOGIN" -eq 0 ]]
        plan=$(show_plan <<< "")
        [[ "$plan" == *"pass --dotfiles"* && "$plan" == *"pass --autologin"* ]]
        setup_dotfiles
        [[ ! -e "$HOME/dotfiles-ran" ]]
        parse_args --dotfiles
        [[ "$DOTFILES" -eq 1 && "$AUTOLOGIN" -eq 0 ]]
        setup_dotfiles
        [[ -f "$HOME/dotfiles-ran" ]]
        rm -f "$HOME/dotfiles-ran"
        DOTFILES=0
        parse_args --only dotfiles
        run_only
        [[ -f "$HOME/dotfiles-ran" ]]
        echo ok
    ' _ "$REPO"
    assert_status 0
    [[ "$output" == *"ok" ]] || fail "unexpected dotfiles output:" "$output"

    # 4. setup_system leaves getty@tty1 untouched by default, enables it with --autologin,
    #    and still skips when display-manager.service is already enabled.
    make_stub "$fakebin" pacman 'exit 0'
    make_stub "$fakebin" usermod 'exit 0'
    make_stub "$fakebin" install '
        args=()
        while (($#)); do
            case "$1" in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac
        done
        exec /usr/bin/install "${args[@]}"
    '
    make_stub "$fakebin" systemctl '
        printf "systemctl %s\n" "$*" >>"'"$calls"'"
        if [[ "$1" == "is-enabled" && "$*" == *"display-manager.service"* ]]; then
            [[ "${FAKE_DM_ENABLED:-0}" -eq 1 ]] && exit 0 || exit 1
        fi
        exit 0
    '
    run_sys() {
        local dm="$1" root="$2"
        shift 2
        : >"$calls"
        env HOME="$fakehome" PATH="$fakebin:/usr/bin:/bin" HAL_SYSTEM_ROOT="$root" \
            PCI_DEVICES_DIR="$BATS_TEST_TMPDIR/empty-pci" FAKE_DM_ENABLED="$dm" bash -c '
                set -euo pipefail
                id() { [[ "${1:-}" == "-u" ]] && { echo 0; return; }; [[ "${1:-}" == "-gn" ]] && { echo users; return; }; return 0; }
                source "$1/install.sh"
                booted() { return 1; }
                shift
                parse_args --system --account alice --no-upgrade "$@"
                setup_system
            ' _ "$REPO" "$@"
    }

    mkdir -p "$BATS_TEST_TMPDIR/empty-pci"
    run run_sys 0 "$sysroot/default"
    assert_status 0
    [[ ! -e "$sysroot/default/etc/systemd/system/getty@tty1.service.d/autologin.conf" ]] || fail "default setup_system wrote autologin.conf"
    ! grep -q "getty@tty1.service" "$calls" || fail "default setup_system touched getty@tty1:" "$(cat "$calls")"

    run run_sys 0 "$sysroot/optin" --autologin
    assert_status 0
    grep -q "ExecStart=-/usr/bin/login -f alice" "$sysroot/optin/etc/systemd/system/getty@tty1.service.d/autologin.conf" || fail "autologin.conf missing or wrong"
    grep -q "systemctl enable getty@tty1.service" "$calls" || fail "--autologin did not enable getty@tty1"

    run run_sys 1 "$sysroot/with-dm" --autologin
    assert_status 0
    [[ ! -e "$sysroot/with-dm/etc/systemd/system/getty@tty1.service.d/autologin.conf" ]] || fail "autologin.conf written despite enabled display manager"
    ! grep -q "systemctl enable getty@tty1.service" "$calls" || fail "getty@tty1 enabled despite display manager"
}

@test "uninstall.sh unlinks stowed files, cleans runtimes, and keeps user configs unless --purge" {
    need stow
    local fakehome="$BATS_TEST_TMPDIR/home" fakebin="$BATS_TEST_TMPDIR/bin"
    local sysroot="$BATS_TEST_TMPDIR/sysroot" scalls="$BATS_TEST_TMPDIR/systemctl.calls"
    mkdir -p "$fakehome/.config/ui" "$fakehome/.config/apps" "$fakehome/.config/hypr" "$fakehome/.config/ghostty" \
        "$fakehome/.gemini/config" "$fakehome/.config/opencode" \
        "$fakehome/.local/bin" "$fakehome/.local/share/hal/dictation" "$fakehome/.local/share/hal/mcp-venv" \
        "$fakehome/.local/state/hal" "$sysroot/etc/pam.d" "$sysroot/etc/systemd/system/getty@tty1.service.d" "$fakebin"
    make_stub "$fakebin" systemctl "printf '%s\n' \"\$*\" >>\"$scalls\"; exit 0"
    make_stub "$fakebin" sudo 'echo "unexpected sudo in dry-run" >&2; exit 99'
    run env HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" bash -c 'source "$1/home/.local/lib/dotfiles/hal-update.sh" && hal_restow_home "$1"' _ "$REPO"
    assert_status 0
    [[ -L "$fakehome/.agents/skills/hal/SKILL.md" ]] || fail "SKILL.md was not stowed"
    [[ "$(readlink "$fakehome/.gemini/config/skills/hal")" == "$fakehome/.agents/skills/hal" ]] || fail "Antigravity skill link missing"
    [[ "$(readlink "$fakehome/.config/opencode/skills/hal")" == "$fakehome/.agents/skills/hal" ]] || fail "OpenCode skill link missing"
    # Simulate machine-local (non-symlink) user configs and installer artifacts.
    rm -f "$fakehome/.config/ui/ui.toml" "$fakehome/.config/apps/apps.toml" "$fakehome/.config/hypr/ui.lua"
    printf '[theme]\nname = "github"\n' >"$fakehome/.config/ui/ui.toml"
    printf 'browser = "ardia"\n' >"$fakehome/.config/apps/apps.toml"
    printf '# generated\n' >"$fakehome/.config/hypr/ui.lua"
    printf 'config-file = arch.conf\n' >"$fakehome/.config/ghostty/config"
    printf 'abc123\n' >"$fakehome/.local/state/hal/synced-rev"
    touch "$fakehome/.local/share/hal/dictation/model.gguf"
    printf '# pam\n' >"$sysroot/etc/pam.d/quickshell"
    printf 'ExecStart=-/usr/bin/login -f %s\n' "$USER" >"$sysroot/etc/systemd/system/getty@tty1.service.d/autologin.conf"

    # Full --dry-run (without --user-only) previews user and /etc without sudo or mutations.
    run env HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" XDG_DATA_HOME="$fakehome/.local/share" \
        XDG_STATE_HOME="$fakehome/.local/state" HAL_SYSTEM_ROOT="$sysroot" \
        PATH="$fakebin:$PATH" "$REPO/uninstall.sh" --dry-run
    assert_status 0
    [[ "$output" == *"[dry-run] rm -rf $sysroot/etc/pam.d/quickshell"* ]] || fail "--dry-run missed /etc preview:" "$output"
    [[ "$output" != *"[OK] Removed"* ]] || fail "--dry-run falsely logged removal:" "$output"
    [[ -f "$sysroot/etc/pam.d/quickshell" ]] || fail "--dry-run removed /etc file"
    [[ -L "$fakehome/.local/bin/hal" ]] || fail "--dry-run removed hal symlink"
    [[ -f "$fakehome/.local/share/hal/dictation/model.gguf" ]] || fail "--dry-run removed dictation model"

    # --user-only --dry-run leaves everything untouched and skips /etc.
    run env HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" XDG_DATA_HOME="$fakehome/.local/share" \
        XDG_STATE_HOME="$fakehome/.local/state" HAL_SYSTEM_ROOT="$sysroot" \
        PATH="$fakebin:$PATH" "$REPO/uninstall.sh" --user-only --dry-run
    assert_status 0
    [[ "$output" != *"$sysroot/etc/pam.d/quickshell"* ]] || fail "--user-only --dry-run inspected /etc:" "$output"

    # --user-only --yes removes links, ~/.agents/skills/hal, runtimes, generated files, and ghostty stub.
    : >"$scalls"
    run env HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" XDG_DATA_HOME="$fakehome/.local/share" \
        XDG_STATE_HOME="$fakehome/.local/state" PATH="$fakebin:$PATH" "$REPO/uninstall.sh" --user-only --yes
    assert_status 0
    [[ ! -e "$fakehome/.local/bin/hal" ]] || fail "hal symlink was not unstowed"
    [[ ! -e "$fakehome/.agents/skills/hal" ]] || fail "~/.agents/skills/hal was not cleaned up"
    [[ ! -L "$fakehome/.gemini/config/skills/hal" ]] || fail "Antigravity skill link was not removed"
    [[ ! -L "$fakehome/.config/opencode/skills/hal" ]] || fail "OpenCode skill link was not removed"
    [[ ! -e "$fakehome/.local/share/hal/dictation" ]] || fail "dictation dir was not removed"
    [[ ! -e "$fakehome/.local/state/hal/synced-rev" ]] || fail "synced-rev was not removed"
    [[ ! -e "$fakehome/.config/ghostty/config" ]] || fail "installer ghostty/config stub was not removed"
    [[ ! -e "$fakehome/.config/hypr/ui.lua" ]] || fail "generated ui.lua was not removed"
    grep -q "disable app-com.mitchellh.ghostty.service" "$scalls" || fail "ghostty service was not disabled"
    [[ -f "$fakehome/.config/ui/ui.toml" ]] || fail "user ui.toml was deleted without --purge"
    [[ -f "$fakehome/.config/apps/apps.toml" ]] || fail "user apps.toml was deleted without --purge"

    # User-edited ghostty/config is preserved; --purge deletes user-owned configs too.
    printf 'font-size = 13\n' >"$fakehome/.config/ghostty/config"
    run env HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" XDG_DATA_HOME="$fakehome/.local/share" \
        XDG_STATE_HOME="$fakehome/.local/state" PATH="$fakebin:$PATH" "$REPO/uninstall.sh" --user-only --purge --yes
    assert_status 0
    [[ -f "$fakehome/.config/ghostty/config" ]] || fail "user-edited ghostty/config was deleted"
    [[ ! -e "$fakehome/.config/ui/ui.toml" ]] || fail "--purge did not remove ui.toml"
    [[ ! -e "$fakehome/.config/apps/apps.toml" ]] || fail "--purge did not remove apps.toml"
}

@test "lock-screen sleep retries after starting quickshell.service and fails if unreachable" {
    local fakebin="$BATS_TEST_TMPDIR/bin" tries="$BATS_TEST_TMPDIR/tries" started="$BATS_TEST_TMPDIR/started"
    mkdir -p "$fakebin"
    printf '0\n' >"$tries"
    make_stub "$fakebin" systemctl "printf '%s\n' \"\$*\" >>\"$started\""
    cat >"$fakebin/qs" <<STUB
#!/usr/bin/env bash
n=\$(cat "$tries")
n=\$((n + 1))
printf '%s\n' "\$n" >"$tries"
[[ "\$n" -ge 3 ]] && exit 0
exit 1
STUB
    chmod +x "$fakebin/qs"

    run env PATH="$fakebin:/usr/bin:/bin" "$REPO/home/.local/libexec/hal/lock-screen" sleep
    assert_status 0
    grep -q "start quickshell.service" "$started" || fail "did not attempt to start quickshell.service"

    # Unreachable quickshell fails loudly instead of returning 0.
    make_stub "$fakebin" qs 'exit 1'
    run env PATH="$fakebin:/usr/bin:/bin" "$REPO/home/.local/libexec/hal/lock-screen" sleep
    [[ "$status" -ne 0 ]] || fail "expected non-zero exit when lock IPC never responds"
}

@test "sysclean gates container prune and unused flatpak data behind --all" {
    local fakebin="$BATS_TEST_TMPDIR/bin" fakehome="$BATS_TEST_TMPDIR/home" log="$BATS_TEST_TMPDIR/calls.log"
    mkdir -p "$fakebin" "$fakehome/.var/app/org.old.App" "$fakehome/.local/state" "$fakehome/.cache"
    make_stub "$fakebin" sudo 'exit 1'
    make_stub "$fakebin" pacman 'exit 0'
    make_stub "$fakebin" gio 'exit 0'
    make_stub "$fakebin" flatpak '[[ "$1" == list ]] && exit 0; exit 0'
    make_stub "$fakebin" podman "printf 'podman %s\n' \"\$*\" >>\"$log\""
    make_stub "$fakebin" docker "printf 'docker %s\n' \"\$*\" >>\"$log\""
    make_stub "$fakebin" systemctl 'exit 0'

    # Default run preserves ~/.var/app leftover and skips container prune.
    run env PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" XDG_STATE_HOME="$fakehome/.local/state" \
        XDG_CACHE_HOME="$fakehome/.cache" "$REPO/home/.local/libexec/hal/sysclean"
    assert_status 0
    [[ -d "$fakehome/.var/app/org.old.App" ]] || fail "default sysclean deleted ~/.var/app data without --all"
    [[ ! -s "$log" ]] || fail "default sysclean pruned containers without --all: $(cat "$log")"

    # With --all, removes leftover flatpak data and runs container prune.
    run env PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" XDG_STATE_HOME="$fakehome/.local/state" \
        XDG_CACHE_HOME="$fakehome/.cache" "$REPO/home/.local/libexec/hal/sysclean" --all
    assert_status 0
    [[ ! -d "$fakehome/.var/app/org.old.App" ]] || fail "sysclean --all did not remove unused ~/.var/app data"
    grep -q "podman system prune -a" "$log" || fail "sysclean --all did not prune podman"
}

@test "notify_action drops stale actions and prunes waiters when notification owner changes" {
    local fakebin="$BATS_TEST_TMPDIR/bin" run_dir="$BATS_TEST_TMPDIR/run" owner_file="$BATS_TEST_TMPDIR/owner"
    mkdir -p "$fakebin" "$run_dir"
    printf ':1.10\n' >"$owner_file"
    make_stub "$fakebin" gdbus "printf \"('%s',)\n\" \"\$(cat \"$owner_file\")\""
    cat >"$fakebin/notify-send" <<STUB
#!/usr/bin/env bash
if [[ -n "\${SWAP_OWNER_TO:-}" ]]; then
    printf '%s\n' "\$SWAP_OWNER_TO" >"$owner_file"
fi
printf 'default\n'
STUB
    chmod +x "$fakebin/notify-send"

    # 1. Same owner before and after: returns the clicked action normally.
    run env PATH="$fakebin:/usr/bin:/bin" XDG_RUNTIME_DIR="$run_dir" \
        bash -c 'source "$1"; notify_action --app-name Screenshot Captured' _ "$REPO/home/.local/lib/dotfiles/capture.sh"
    assert_status 0
    [[ "$output" == "default" ]] || fail "expected default action on same owner, got: $output"

    # 2. Owner changes while notify-send is waiting (Quickshell restart): stale action is suppressed.
    run env PATH="$fakebin:/usr/bin:/bin" XDG_RUNTIME_DIR="$run_dir" SWAP_OWNER_TO=":1.20" \
        bash -c 'source "$1"; notify_action --app-name Screenshot Captured' _ "$REPO/home/.local/lib/dotfiles/capture.sh"
    assert_status 0
    [[ -z "$output" ]] || fail "expected stale action after restart to be suppressed, got: $output"

    # 3. A new waiter under :1.20 prunes a lingering waiter recorded under :1.10.
    sleep 30 &
    local stale_pid=$!
    mkdir -p "$run_dir/hal-notify-waiters"
    printf ':1.10\n' >"$run_dir/hal-notify-waiters/$stale_pid"
    run env PATH="$fakebin:/usr/bin:/bin" XDG_RUNTIME_DIR="$run_dir" \
        bash -c 'source "$1"; notify_action --app-name Screenshot Captured' _ "$REPO/home/.local/lib/dotfiles/capture.sh"
    assert_status 0
    [[ "$output" == "default" ]] || fail "expected default action after pruning, got: $output"
    ! kill -0 "$stale_pid" 2>/dev/null || { kill "$stale_pid" 2>/dev/null || true; fail "stale waiter PID was not pruned"; }
}

@test "check-updates notifies on official updates and pacnew files and stays quiet on transient errors" {
    setup_bin_env
    local notif_log="$BATS_TEST_TMPDIR/notif.log"
    make_stub "$fakebin" checkupdates 'printf "linux 6.13 -> 6.14\nbash 5.2 -> 5.3\n"'
    make_stub "$fakebin" pacdiff 'printf "/etc/pacman.conf.pacnew\n"'
    make_stub "$fakebin" notify-send "printf '%s\n' \"\$*\" >>\"$notif_log\""
    make_stub "$fakebin" ghostty 'exit 0'

    run_env "$REPO/home/.local/libexec/hal/check-updates"
    assert_status 0
    grep -q 'Available updates (2)' "$notif_log"
    grep -q '.pacnew files: 1' "$notif_log"

    # Transient checkupdates failure (exit 1) must exit 0 silently without spamming notifications.
    : >"$notif_log"
    make_stub "$fakebin" checkupdates 'exit 1'
    run_env "$REPO/home/.local/libexec/hal/check-updates"
    assert_status 0
    [[ ! -s "$notif_log" ]]
}

@test "hal update --self reconciles pending system/reload, manual git pull, drift, and TTY sudo" {
    need stow python3
    local origin="$BATS_TEST_TMPDIR/origin.git" work="$BATS_TEST_TMPDIR/work" live="$BATS_TEST_TMPDIR/live"
    local fakehome="$BATS_TEST_TMPDIR/home" fakebin="$BATS_TEST_TMPDIR/bin" sysroot="$BATS_TEST_TMPDIR/sysroot"
    local rundir="$BATS_TEST_TMPDIR/run" statedir="$BATS_TEST_TMPDIR/state" calls="$BATS_TEST_TMPDIR/calls.log"
    local sudo_flag="$BATS_TEST_TMPDIR/sudo.ok"
    mkdir -p "$fakehome/.local/share/hal/dictation-venv/bin" \
        "$fakebin" "$sysroot/etc" "$rundir" "$statedir"
    : >"$calls"
    printf '#!/usr/bin/env bash\nexit 0\n' >"$fakehome/.local/share/hal/dictation-venv/bin/python"
    chmod +x "$fakehome/.local/share/hal/dictation-venv/bin/python"

    git init --bare --initial-branch=main "$origin" >/dev/null
    git clone -q "$origin" "$work"
    git -C "$work" config user.email "test@example.com"
    git -C "$work" config user.name "Test"
    git -C "$work" config core.hooksPath /dev/null
    mkdir -p "$work/home/.local/bin" "$work/home/.local/lib/dotfiles" "$work/home/.local/libexec/hal" \
        "$work/home/.config/hypr" "$work/home/.config/quickshell" "$work/etc"
    printf '0.4.0\n' >"$work/VERSION"
    printf 'pkg-a\n' >"$work/packages.txt"
    printf 'v1\n' >"$work/etc/hal-test.conf"
    cp "$work/etc/hal-test.conf" "$sysroot/etc/hal-test.conf"
    cp "$REPO/.stowrc" "$work/.stowrc"
    cp "$REPO/home/.local/bin/hal" "$work/home/.local/bin/hal"
    cp "$REPO/home/.local/lib/dotfiles/"{common,tasks,hal-update,pkgbuilds}.sh "$work/home/.local/lib/dotfiles/"
    cp "$REPO/home/.local/libexec/hal/sysupdate" "$work/home/.local/libexec/hal/sysupdate"
    printf '#!/usr/bin/env bash\nprintf "install.sh %%s\\n" "$*" >>"%s"\n' "$calls" >"$work/install.sh"
    chmod +x "$work/install.sh" "$work/home/.local/bin/hal" "$work/home/.local/libexec/hal/sysupdate"
    git -C "$work" add -A && git -C "$work" commit -q -m "hal: initial" && git -C "$work" push -q -u origin main

    git clone -q "$origin" "$live"
    git -C "$live" config user.email "test@example.com"
    git -C "$live" config user.name "Test"
    git -C "$live" config core.hooksPath /dev/null
    (cd "$live" && stow --target "$fakehome" home)

    make_stub "$fakebin" sudo <<EOF
if [[ "\$1" == "-v" ]]; then
    printf 'sudo -v\n' >>"$calls"
    : >"$sudo_flag"
    exit 0
fi
[[ -f "$sudo_flag" ]] || exit 1
[[ "\$1" == "-n" ]] && shift
[[ "\$1" == "true" ]] && exit 0
[[ "\$1" == "env" ]] && shift
while [[ "\${1:-}" == *=* ]]; do export "\$1"; shift; done
exec "\$@"
EOF
    make_stub "$fakebin" pacman '[[ "$1" == "-T" ]] && exit 0; exit 1'
    make_stub "$fakebin" uv 'exit 0'
    make_stub "$fakebin" makepkg 'exit 0'
    make_stub "$fakebin" hyprctl "[[ \"\$1\" == \"reload\" ]] && printf 'hyprctl reload\n' >>\"$calls\"; exit 0"
    make_stub "$fakebin" systemctl "[[ \"\$*\" == *\"restart quickshell.service\"* ]] && printf 'restart quickshell\n' >>\"$calls\"; exit 0"

    run_self() {
        (cd "$BATS_TEST_TMPDIR" && env PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" \
            XDG_RUNTIME_DIR="$rundir" XDG_STATE_HOME="$statedir" XDG_DATA_HOME="$fakehome/.local/share" \
            HAL_SYSTEM_ROOT="$sysroot" HYPRLAND_INSTANCE_SIGNATURE="test-sig" \
            "$fakehome/.local/bin/hal" update --self </dev/null)
    }

    # 1. Pending system step when sudo unavailable: never falsely reports Up to date until synced.
    printf 'pkg-b\n' >>"$work/packages.txt"
    git -C "$work" commit -q -am "hal: add pkg-b" && git -C "$work" push -q origin main
    run run_self
    assert_status 0
    grep -qx "system" "$statedir/hal/pending" || fail "system not recorded in pending"
    [[ "$(<"$statedir/hal/synced-rev")" == "$(git -C "$live" rev-parse HEAD)" ]] || fail "synced-rev not updated"

    run run_self
    assert_status 0
    [[ "$output" == *"Pending sync"* && "$output" != *"Up to date"* ]] || fail "expected Pending sync without sudo:" "$output"

    : >"$sudo_flag"
    run run_self
    assert_status 0
    [[ "$output" == *"Synced"* ]] || fail "expected Synced once sudo became available:" "$output"
    grep -q "install.sh --system" "$calls" || fail "pending system sync did not run"
    [[ ! -e "$statedir/hal/pending" ]] || fail "pending file not cleared after sync"

    run run_self
    assert_status 0
    [[ "$output" == *"Up to date"* ]] || fail "expected Up to date once fully synced:" "$output"

    # 2. Pending reload when session is locked reconciles after unlock at same HEAD.
    printf '# hypr\n' >"$work/home/.config/hypr/extra.conf"
    git -C "$work" add -A && git -C "$work" commit -q -m "hal: hypr change" && git -C "$work" push -q origin main
    : >"$rundir/quickshell-locked"
    : >"$calls"
    run run_self
    assert_status 0
    grep -qx "reload" "$statedir/hal/pending" || fail "reload not recorded in pending while locked"
    ! grep -q "hyprctl reload" "$calls" || fail "reloaded while locked"

    rm -f "$rundir/quickshell-locked"
    run run_self
    assert_status 0
    [[ "$output" == *"Synced"* ]] || fail "expected Synced after unlocking:" "$output"
    grep -q "hyprctl reload" "$calls" || fail "pending Hyprland reload did not run"
    grep -q "restart quickshell" "$calls" || fail "pending Quickshell reload did not run"

    # 3. Manual git pull + pkgbuilds change reconciles at same HEAD via synced-rev diff.
    mkdir -p "$work/home/.local/share/pkgbuilds/demo"
    printf 'pkgname=demo\npkgver=1.0\npkgrel=1\n_latest() { echo 1.0; }\n' >"$work/home/.local/share/pkgbuilds/demo/PKGBUILD"
    printf '// pulled\n' >"$work/home/.config/quickshell/pulled.qml"
    git -C "$work" add -A && git -C "$work" commit -q -m "hal: add demo pkgbuild" && git -C "$work" push -q origin main
    git -C "$live" pull --ff-only -q origin main
    : >"$calls"
    run run_self
    assert_status 0
    [[ "$output" == *"Synced"* ]] || fail "expected Synced after manual git pull:" "$output"
    [[ -L "$fakehome/.config/quickshell/pulled.qml" ]] || fail "manual pull file not stowed"
    grep -q "install.sh --only pkgbuilds" "$calls" || fail "pkgbuilds sync skipped after manual pull"

    # 4. Same-HEAD drift (missing stow link, missing dictation-venv, drifted etc/) + interactive TTY sudo -v prompt.
    rm -f "$fakehome/.config/quickshell/pulled.qml" "$fakehome/.local/share/hal/dictation-venv/bin/python" "$sudo_flag"
    printf 'drifted\n' >"$sysroot/etc/hal-test.conf"
    : >"$calls"
    run env PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" \
        XDG_RUNTIME_DIR="$rundir" XDG_STATE_HOME="$statedir" XDG_DATA_HOME="$fakehome/.local/share" \
        HAL_SYSTEM_ROOT="$sysroot" HYPRLAND_INSTANCE_SIGNATURE="test-sig" \
        python3 -c 'import pty, sys; status = pty.spawn(sys.argv[1:]); sys.exit((status >> 8) & 0xff)' \
        "$fakehome/.local/bin/hal" update --self
    assert_status 0
    [[ -L "$fakehome/.config/quickshell/pulled.qml" ]] || fail "missing stow link not repaired"
    grep -q "sudo -v" "$calls" || fail "interactive TTY did not prompt sudo -v for drifted etc/"
    grep -q "install.sh --system" "$calls" || fail "drifted etc/ did not trigger system sync"
    grep -q "install.sh --only dictation" "$calls" || fail "missing dictation-venv did not trigger dictation sync"
}

@test "sysupdate updates outdated pkgbuilds, handles offline checks, and surfaces hal health issues" {
    setup_sysupdate_env
    local pb="$fakehome/.local/share/pkgbuilds" builds="$BATS_TEST_TMPDIR/builds.log"
    mkdir -p "$pb/current-pkg" "$pb/outdated-pkg" "$pb/offline-pkg" "$pb/uninstalled-pkg"
    : >"$builds"

    printf 'pkgname=current-pkg\npkgver=1.0.0\npkgrel=1\n_latest() { echo 1.0.0; }\n' >"$pb/current-pkg/PKGBUILD"
    printf 'pkgname=outdated-pkg\npkgver=1.0.0\npkgrel=1\n_latest() { echo 1.2.0; }\n' >"$pb/outdated-pkg/PKGBUILD"
    printf 'pkgname=offline-pkg\npkgver=2.0.0\npkgrel=1\n_latest() { return 1; }\n' >"$pb/offline-pkg/PKGBUILD"
    printf 'pkgname=uninstalled-pkg\npkgver=1.0.0\npkgrel=1\n_latest() { echo 9.9.9; }\n' >"$pb/uninstalled-pkg/PKGBUILD"

    make_stub "$fakebin" sudo 'exit 0'
    make_stub "$fakebin" pacman <<'EOF'
[[ "$1" == "-Q" ]] || exit 0
case "$2" in
current-pkg) echo "current-pkg 1.0.0-1" ;;
outdated-pkg) echo "outdated-pkg 1.0.0-1" ;;
offline-pkg) echo "offline-pkg 2.0.0-1" ;;
*) exit 1 ;;
esac
EOF
    make_stub "$fakebin" updpkgsums 'exit 0'
    make_stub "$fakebin" makepkg "grep -E '^pkg(name|ver)=' PKGBUILD | tr '\n' ' ' >>\"$builds\"; printf '\n' >>\"$builds\""
    make_stub "$fakebin" hal <<'EOF'
if [[ "$1" == "health" && "$2" == "--json" ]]; then
    printf '{"healthy":false,"issues":["configerror: bad bind","runtime warn (quickshell @ Bar.qml): binding loop"],"runtimeErrors":{"errors":0,"warnings":1}}\n'
    exit 1
fi
exit 0
EOF
    for noop in flatpak nvim uv zsh tldr notify-send fwupdmgr pacdiff hyprctl systemctl; do
        make_stub "$fakebin" "$noop" 'exit 0'
    done

    run env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
        PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" \
        XDG_CONFIG_HOME="$fakehome/.config" XDG_STATE_HOME="$BATS_TEST_TMPDIR/state" \
        XDG_DATA_HOME="$fakehome/.local/share" XDG_CACHE_HOME="$BATS_TEST_TMPDIR/cache" \
        PACMAN_LOG="$BATS_TEST_TMPDIR/no-pacman.log" HYPRLAND_INSTANCE_SIGNATURE="test-sig" \
        "$REPO/home/.local/libexec/hal/sysupdate" </dev/null
    assert_status 0
    [[ "$output" == *"PKGBUILDs"* ]] || fail "missing PKGBUILDs step:" "$output"
    [[ "$output" == *"outdated-pkg"* && "$output" == *"1.0.0 → 1.2.0"* ]] || fail "missing outdated pkgbuild update:" "$output"
    [[ "$output" == *"offline-pkg"* && "$output" == *"check failed (offline?)"* ]] || fail "offline pkgbuild not handled gracefully:" "$output"
    [[ "$output" == *"1 updated, 1 failed"* ]] || fail "unexpected PKGBUILDs summary:" "$output"
    grep -q "pkgname=outdated-pkg pkgver=1.2.0" "$builds" || fail "makepkg did not build outdated-pkg 1.2.0:" "$(cat "$builds")"
    ! grep -q "current-pkg\|uninstalled-pkg\|offline-pkg" "$builds" || fail "unexpected pkgbuild rebuilt:" "$(cat "$builds")"
    [[ "$output" == *"Health: configerror: bad bind"* ]] || fail "missing hal health configerror in Needs you:" "$output"
    [[ "$output" == *"Health: runtime warn (quickshell @ Bar.qml): binding loop"* ]] || fail "missing hal health runtime warning in Needs you:" "$output"
}

@test "weather view exposes clickable R refresh button bound to Weather.refresh and Weather.loading (HAL-392)" {
    grep -q 'readonly property bool loading:' "$REPO/home/.config/quickshell/Weather.qml"
    grep -q 'icon: "rotate-cw"' "$REPO/home/.config/quickshell/views/WeatherView.qml"
    grep -q 'key: "R"' "$REPO/home/.config/quickshell/views/WeatherView.qml"
    grep -q 'onClicked: Weather.refresh()' "$REPO/home/.config/quickshell/views/WeatherView.qml"
}

@test "sysupdate runs sysupdate.d hooks before Neovim plugins so lockfiles stay clean" {
    setup_sysupdate_env
    local order="$BATS_TEST_TMPDIR/order.log"
    mkdir -p "$fakehome/.local/share/nvim/lazy/lazy.nvim" "$fakehome/.config/sysupdate.d"
    : >"$order"

    make_stub "$fakebin" sudo 'exit 0'
    make_stub "$fakehome/.config/sysupdate.d" dotfiles.sh "sleep 0.1; printf 'dotfiles\n' >>\"$order\"; echo 'Up to date'"
    make_stub "$fakebin" nvim "printf 'nvim\n' >>\"$order\""
    for noop in flatpak uv zsh tldr notify-send fwupdmgr pacdiff hyprctl systemctl; do
        make_stub "$fakebin" "$noop" 'exit 0'
    done

    run_sysupdate
    assert_status 0
    [[ "$(tr '\n' ',' <"$order")" == "dotfiles,nvim," ]] || fail "expected dotfiles hook to finish before nvim:" "$(cat "$order")"
}
