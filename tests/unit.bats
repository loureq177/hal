#!/usr/bin/env bats
# Unit and regression tests for JS modules, Python tools, and shell scripts.

load helpers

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

@test "python tools and libraries pass unit tests" {
    run python3 -B -m unittest "$BATS_TEST_DIRNAME/tools/unit_py.py"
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
    [[ "$output" == *"hyprland.webp"* ]] || fail "wallpaper list missed stowed default wallpaper:" "$output"

    run "$HOME/.local/libexec/hal/wallpaper" set hyprland
    assert_status 0
    [[ "$(cat "$XDG_CACHE_HOME/wallpaper/current")" == *"hyprland.webp" ]] || fail "wallpaper set stem did not resolve hyprland.webp"

    run "$HOME/.local/libexec/hal/wallpaper" thumbs
    assert_status 0
    [[ "$output" == *$'\t'* ]] || fail "wallpaper thumbs did not output tab-separated pairs:" "$output"
    if command -v ffmpeg >/dev/null 2>&1; then
        [[ "$output" == *"$XDG_CACHE_HOME/wallpaper/thumbs/"*".jpg"* ]] || fail "wallpaper thumbs did not cache JPEG thumbnails:" "$output"
    fi
}

@test "tasks.sh runs steps in parallel, records logs, prints details, and counts failures" {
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
        run_tasks "Testing"
        echo "FAILED=$TASKS_FAILED"
    ' _ "$REPO" "$log"
    assert_status 0
    [[ "$output" == *"✓ Alpha"* && "$output" == *"1 updated"* ]] || fail "missing ok row:" "$output"
    [[ "$output" == *"⚠ Beta"* && "$output" == *"2 orphans"* ]] || fail "missing warn row:" "$output"
    [[ "$output" == *"✗ Gamma"* && "$output" == *"Failed (exit 7)"* ]] || fail "missing fail row:" "$output"
    [[ "$output" == *"pkg  1 → 2"* ]] || fail "missing task_detail output:" "$output"
    [[ "$output" == *"FAILED=1"* ]] || fail "TASKS_FAILED not incremented:" "$output"
    grep -q "noisy line" "$log" || fail "full step output missing from TASKS_LOG"
}

@test "record-screen clamps camera shape proportionally and offsets top corners below the bar" {
    need jq
    local fakebin="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$fakebin" "$BATS_TEST_TMPDIR/home/.local/lib/dotfiles" "$BATS_TEST_TMPDIR/cfg/ui" "$BATS_TEST_TMPDIR/cfg/quickshell"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$BATS_TEST_TMPDIR/home/.local/lib/dotfiles/capture.sh"
    cp "$REPO/home/.config/ui/ui.sh" "$BATS_TEST_TMPDIR/cfg/ui/ui.sh"
    cp "$REPO/home/.config/quickshell/ui.json" "$BATS_TEST_TMPDIR/cfg/quickshell/ui.json"
    printf '{"recordCamX":250,"recordCamY":750,"recordCamW":240,"recordCamH":240}\n' >"$BATS_TEST_TMPDIR/cfg/quickshell/prefs.json"

    cat >"$fakebin/hyprctl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
monitors)
    echo '[{"x":0,"y":0,"width":1920,"height":1080,"scale":1,"transform":0,"focused":true,"activeWorkspace":{"id":1}}]'
    ;;
workspaces)
    echo "[{\"id\":1,\"hasfullscreen\":${FAKE_FS:-false}}]"
    ;;
esac
EOF
    chmod +x "$fakebin/hyprctl"

    run env PATH="$fakebin:$PATH" HOME="$BATS_TEST_TMPDIR/home" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run" \
        bash -c '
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
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$fakehome/.local/share/zinit/zinit.git" "$fakehome/.local/share/nvim/lazy/lazy.nvim"
    cp "$REPO/home/.local/lib/dotfiles/"*.sh "$fakehome/.local/lib/dotfiles/"
    printf '# stub\n' >"$fakehome/.local/share/zinit/zinit.git/zinit.zsh"

    cat >"$fakebin/sudo" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    cat >"$fakebin/flatpak" <<'EOF'
#!/usr/bin/env bash
printf ' 1.\t[✓]\torg.mozilla.firefox\tstable\tu\tflathub\n'
EOF
    cat >"$fakebin/nvim" <<'EOF'
#!/usr/bin/env bash
printf '[catppuccin]   checkout | Previous HEAD position was edefef7 old\n'
printf '[catppuccin]   checkout | HEAD is now at df22a70 new\n'
EOF
    cat >"$fakebin/uv" <<'EOF'
#!/usr/bin/env bash
printf 'Updated tool-a v1.0.0 -> v1.1.0\n'
printf 'error: Failed to upgrade tool-b\n'
printf '  cause: Distribution not found\n'
EOF
    cat >"$fakebin/zsh" <<'EOF'
#!/usr/bin/env bash
printf 'Updating zsh-users/zsh-autosuggestions\n'
printf '   1234567..abcdef0  master -> origin/master\n'
EOF
    cat >"$fakebin/tldr" <<'EOF'
#!/usr/bin/env bash
printf 'Cache is already up to date.\n'
EOF
    local compose_dir="$BATS_TEST_TMPDIR/stacks/kaneo"
    local broken_dir="$BATS_TEST_TMPDIR/stacks/broken"
    local podman_state="$BATS_TEST_TMPDIR/podman-pulled"
    mkdir -p "$compose_dir" "$broken_dir" "$fakehome/.config/sysupdate.d"
    cat >"$fakebin/podman" <<EOF
#!/usr/bin/env bash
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
    cat >"$fakebin/podman-compose" <<EOF
#!/usr/bin/env bash
[[ "\$PWD" == "$broken_dir" ]] && exit 1
[[ "\$1" == "up" ]] && touch "$podman_state"
exit 0
EOF
    cat >"$fakehome/.config/sysupdate.d/personal-tools.sh" <<'EOF'
#!/usr/bin/env bash
echo "2 updated"
EOF
    printf '#!/usr/bin/env bash\necho skipped\n' >"$fakehome/.config/sysupdate.d/not-executable.sh"
    for noop in notify-send fwupdmgr pacdiff hyprctl; do
        printf '#!/usr/bin/env bash\nexit 1\n' >"$fakebin/$noop"
    done
    printf '#!/usr/bin/env bash\nexit 0\n' >"$fakebin/systemctl"
    chmod +x "$fakebin"/{sudo,flatpak,nvim,uv,zsh,tldr,podman,podman-compose,notify-send,fwupdmgr,pacdiff,systemctl,hyprctl} \
        "$fakehome/.config/sysupdate.d/personal-tools.sh"

    run env -u HYPRLAND_INSTANCE_SIGNATURE PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" \
        XDG_CONFIG_HOME="$fakehome/.config" XDG_STATE_HOME="$BATS_TEST_TMPDIR/state" XDG_DATA_HOME="$fakehome/.local/share" \
        PACMAN_LOG="$BATS_TEST_TMPDIR/no-pacman.log" \
        "$REPO/home/.local/libexec/hal/sysupdate"
    assert_status 0
    [[ "$output" != *"Local builds"* ]] || fail "unexpected Local builds section:" "$output"
    [[ "$output" == *"org.mozilla.firefox"* ]] || fail "missing flatpak detail row:" "$output"
    [[ "$output" == *"catppuccin"* && "$output" == *"edefef7 → df22a70"* ]] || fail "missing nvim detail row:" "$output"
    [[ "$output" == *"tool-a"* && "$output" == *"v1.0.0 → v1.1.0"* ]] || fail "missing uv upgrade detail row:" "$output"
    [[ "$output" == *"tool-b"* && "$output" == *"failed: Distribution not found"* ]] || fail "missing uv error detail row:" "$output"
    [[ "$output" == *"⚠"* && "$output" == *"1 updated, 1 failed"* ]] || fail "missing uv warning summary:" "$output"
    [[ "$output" == *"zsh-users/zsh-autosuggestions"* && "$output" == *"1234567 → abcdef0"* ]] || fail "missing zsh detail row:" "$output"
    [[ "$output" == *"Containers"* && "$output" == *"kaneo_kaneo_1"* && "$output" == *"aaaaaaaaaaaa → bbbbbbbbbbbb"* ]] || fail "missing containers update row:" "$output"
    [[ "$output" == *"kaneo_worker_1"* && "$output" == *"(new) → cccccccccccc"* ]] || fail "missing new container row:" "$output"
    [[ "$output" == *"broken"* && "$output" == *"2 updated, 1 failed"* ]] || fail "missing failed container summary:" "$output"
    [[ "$output" == *"personal-tools"* && "$output" == *"2 updated"* ]] || fail "missing sysupdate.d hook row:" "$output"
    [[ "$output" == *"Ignored non-executable hook"* && "$output" == *"not-executable.sh"* ]] || fail "missing non-executable hook warning:" "$output"
}

@test "sysupdate step_zsh names updated plugins from git HEAD instead of git Updating hash lines" {
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local plug="$fakehome/.local/share/zinit/plugins/jeffreytse---zsh-vi-mode"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$fakehome/.local/share/zinit/zinit.git" "$plug"
    cp "$REPO/home/.local/lib/dotfiles/"*.sh "$fakehome/.local/lib/dotfiles/"
    printf '# stub\n' >"$fakehome/.local/share/zinit/zinit.git/zinit.zsh"
    git_clean() { env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git "$@"; }
    git_clean -C "$plug" init -q
    git_clean -C "$plug" config user.email "test@example.com"
    git_clean -C "$plug" config user.name "Test"
    printf 'v1\n' >"$plug/plugin.zsh"
    git_clean -C "$plug" add plugin.zsh && git_clean -C "$plug" commit -qm "v1"
    local rev1
    rev1=$(git_clean -C "$plug" rev-parse --short HEAD)

    cat >"$fakebin/zsh" <<EOF
#!/usr/bin/env bash
printf 'v2\n' >"$plug/plugin.zsh"
env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$plug" add plugin.zsh
env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$plug" commit -qm "v2"
rev2=\$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$plug" rev-parse --short HEAD)
printf 'Updating %s..%s\nFast-forward\n' "$rev1" "\$rev2"
EOF
    for noop in sudo flatpak nvim uv tldr podman notify-send fwupdmgr pacdiff hyprctl systemctl; do
        printf '#!/usr/bin/env bash\nexit 0\n' >"$fakebin/$noop"
    done
    chmod +x "$fakebin"/*

    run env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u HYPRLAND_INSTANCE_SIGNATURE PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" \
        XDG_CONFIG_HOME="$fakehome/.config" XDG_STATE_HOME="$BATS_TEST_TMPDIR/state" XDG_DATA_HOME="$fakehome/.local/share" \
        PACMAN_LOG="$BATS_TEST_TMPDIR/no-pacman.log" \
        "$REPO/home/.local/libexec/hal/sysupdate"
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
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local rundir="$BATS_TEST_TMPDIR/run"
    local log="$BATS_TEST_TMPDIR/systemd-run.log"
    local notify_args="$BATS_TEST_TMPDIR/notify-args.log"
    mkdir -p "$fakebin" "$rundir"

    cat >"$fakebin/pw-play" <<'EOF'
#!/usr/bin/env bash
exec sleep 10
EOF
    cat >"$fakebin/notify-send" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >"$notify_args"
echo 42
[[ -n "\${FAKE_ACTION:-}" ]] && echo "\$FAKE_ACTION"
EOF
    cat >"$fakebin/systemd-run" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$log"
EOF
    chmod +x "$fakebin/pw-play" "$fakebin/notify-send" "$fakebin/systemd-run"

    # 1. Repeat action spawns a detached transient unit for the same duration.
    rm -f "$log" "$notify_args"
    run env PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" FAKE_ACTION=repeat \
        "$REPO/home/.local/libexec/hal/timer" --ring 90
    assert_status 0
    grep -q -- "-A repeat=Repeat" "$notify_args" || fail "missing Repeat action in notify-send args"
    grep -q -- "-A stop=Stop" "$notify_args" || fail "missing Stop action in notify-send args"
    [[ -f "$log" ]] || fail "Repeat did not invoke systemd-run"
    grep -q -- "--no-block -- .*timer 90s" "$log" || fail "unexpected systemd-run args:" "$(cat "$log")"
    [[ ! -e "$rundir/timer-ring" ]] || fail "timer-ring file was not cleaned up"

    # 2. Stop action does not restart the timer.
    rm -f "$log"
    run env PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" FAKE_ACTION=stop \
        "$REPO/home/.local/libexec/hal/timer" --ring 90
    assert_status 0
    [[ ! -f "$log" ]] || fail "Stop should not invoke systemd-run:" "$(cat "$log")"

    # 3. Dismiss/close without action does not restart the timer.
    rm -f "$log"
    run env PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" FAKE_ACTION="" \
        "$REPO/home/.local/libexec/hal/timer" --ring 90
    assert_status 0
    [[ ! -f "$log" ]] || fail "Close should not invoke systemd-run:" "$(cat "$log")"
}

@test "record-screen ask_overlay sends unique tokens, ignores stale answers, and matches replies" {
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    mkdir -p "$fakehome/.local/lib/dotfiles" "$BATS_TEST_TMPDIR/cfg/ui" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"
    cp "$REPO/home/.config/ui/ui.sh" "$BATS_TEST_TMPDIR/cfg/ui/ui.sh"

    # Simulate RecordOverlay answering two identical countdowns plus a placement request,
    # injecting a stale-token answer before the matching one on the first request.
    (
        for n in 1 2 3; do
            for _ in $(seq 1 100); do
                [[ -s "$rundir/record_overlay_req" ]] && break
                sleep 0.01
            done
            read -r tok rest <"$rundir/record_overlay_req"
            printf '%s\n' "$tok" >>"$rundir/tokens.log"
            if [[ "$n" == 1 ]]; then
                printf 'stale_tok cancel\n' >"$rundir/record_overlay_ans"
                sleep 0.05
            fi
            if [[ "$rest" == place* ]]; then
                printf '%s ok 100 200 360 202\n' "$tok" >"$rundir/record_overlay_ans"
            else
                printf '%s go\n' "$tok" >"$rundir/record_overlay_ans"
            fi
            for _ in $(seq 1 100); do
                [[ ! -e "$rundir/record_overlay_req" ]] && break
                sleep 0.01
            done
        done
    ) &
    local responder=$!

    run env HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" XDG_RUNTIME_DIR="$rundir" \
        bash -c '
            set -euo pipefail
            source "$1/home/.local/libexec/hal/record-screen"
            a1=$(ask_overlay "countdown 0,0 1920x1080 3")
            a2=$(ask_overlay "countdown 0,0 1920x1080 3")
            a3=$(ask_overlay "place 0,0 1920x1080 34")
            printf "a1=%s\na2=%s\na3=%s\n" "$a1" "$a2" "$a3"
        ' _ "$REPO"
    wait "$responder"
    assert_status 0
    [[ "$output" == *"a1=go"* ]] || fail "first countdown did not ignore stale token or return go:" "$output"
    [[ "$output" == *"a2=go"* ]] || fail "second identical countdown failed:" "$output"
    [[ "$output" == *"a3=ok 100 200 360 202"* ]] || fail "placement reply parsed incorrectly:" "$output"

    local unique_tokens
    unique_tokens=$(sort -u "$rundir/tokens.log" | wc -l)
    [[ "$unique_tokens" -eq 3 ]] || fail "expected 3 distinct overlay tokens, got $unique_tokens"
}

@test "dictation pauses only playing MPRIS players on start and resumes them on stop" {
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    local log="$BATS_TEST_TMPDIR/playerctl.log"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"

    cat >"$fakebin/playerctl" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-a" ]]; then
    printf 'music\tPlaying\n'
    printf 'browser.instance1\tPaused\n'
    printf 'playerctld\tPlaying\n'
    exit 0
fi
printf '%s\n' "$*" >>"$PLAYERCTL_LOG"
EOF
    chmod +x "$fakebin/playerctl"

    run env HOME="$fakehome" PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" PLAYERCTL_LOG="$log" \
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
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    local clip="$BATS_TEST_TMPDIR/clip.txt"
    local open_log="$BATS_TEST_TMPDIR/open.log"
    local notify_args="$BATS_TEST_TMPDIR/notify.args"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$BATS_TEST_TMPDIR/cfg/ui" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"
    cp "$REPO/home/.config/ui/ui.sh" "$BATS_TEST_TMPDIR/cfg/ui/ui.sh"
    touch "$BATS_TEST_TMPDIR/clip.mp4"

    cat >"$fakebin/notify-send" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$NOTIFY_ARGS"
printf '%s\n' "$FAKE_ACTION"
EOF
    cat >"$fakebin/wl-copy" <<'EOF'
#!/usr/bin/env bash
cat >"$CLIP_FILE"
EOF
    cat >"$fakebin/xdg-mime" <<'EOF'
#!/usr/bin/env bash
echo "yazi.desktop"
EOF
    cat >"$fakebin/yazi" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    cat >"$fakebin/ghostty" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$OPEN_LOG"
EOF
    chmod +x "$fakebin"/*

    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" XDG_RUNTIME_DIR="$rundir" \
        NOTIFY_ARGS="$notify_args" CLIP_FILE="$clip" OPEN_LOG="$open_log" FAKE_ACTION=copy \
        bash -c 'source "$1/home/.local/libexec/hal/record-screen"; notify_saved "$2"' _ "$REPO" "$BATS_TEST_TMPDIR/clip.mp4"
    assert_status 0
    grep -q -- "-A copy=Copy path" "$notify_args" || fail "missing Copy path action:" "$(cat "$notify_args")"
    grep -q -- "-A reveal=Go to file" "$notify_args" || fail "missing Go to file action:" "$(cat "$notify_args")"
    [[ "$(cat "$clip")" == "$BATS_TEST_TMPDIR/clip.mp4" ]] || fail "wl-copy did not receive file path:" "$(cat "$clip")"

    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" XDG_RUNTIME_DIR="$rundir" \
        NOTIFY_ARGS="$notify_args" CLIP_FILE="$clip" OPEN_LOG="$open_log" FAKE_ACTION=reveal \
        bash -c 'source "$1/home/.local/libexec/hal/record-screen"; notify_saved "$2"; sleep 0.05' _ "$REPO" "$BATS_TEST_TMPDIR/clip.mp4"
    assert_status 0
    grep -q -- "+new-window -e yazi $BATS_TEST_TMPDIR/clip.mp4" "$open_log" || fail "reveal did not launch yazi on file:" "$(cat "$open_log")"
}

@test "record-screen mic loopback follows default source changes while recording" {
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    local default="$BATS_TEST_TMPDIR/default_source"
    local log="$BATS_TEST_TMPDIR/pactl.log"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$BATS_TEST_TMPDIR/cfg/ui" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"
    cp "$REPO/home/.config/ui/ui.sh" "$BATS_TEST_TMPDIR/cfg/ui/ui.sh"
    printf 'micA\n' >"$default"
    : >"$log"

    cat >"$fakebin/pactl" <<'EOF'
#!/usr/bin/env bash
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
    cat >"$fakebin/wpctl" <<'EOF'
#!/usr/bin/env bash
echo "Volume: 1.00"
EOF
    chmod +x "$fakebin"/*

    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" XDG_RUNTIME_DIR="$rundir" \
        DEFAULT_SOURCE_FILE="$default" CALL_LOG="$log" \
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
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local rundir="$BATS_TEST_TMPDIR/run"
    local state="$BATS_TEST_TMPDIR/enabled"
    local calls="$BATS_TEST_TMPDIR/busctl.log"
    mkdir -p "$fakebin" "$rundir"
    printf 'false\n' >"$state"

    cat >"$fakebin/upower" <<'EOF'
#!/usr/bin/env bash
echo "/org/freedesktop/UPower/devices/battery_BAT0"
EOF
    cat >"$fakebin/busctl" <<'EOF'
#!/usr/bin/env bash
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
    chmod +x "$fakebin"/*

    run env PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" STATE_FILE="$state" CALLS_FILE="$calls" \
        "$REPO/home/.local/libexec/hal/battery-care" on
    assert_status 0
    [[ "$(cat "$rundir/battery_care")" == "on" ]] || fail "expected on marker"

    # Second 'on' is idempotent (no redundant busctl call).
    run env PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" STATE_FILE="$state" CALLS_FILE="$calls" \
        "$REPO/home/.local/libexec/hal/battery-care" on
    assert_status 0
    [[ "$(wc -l <"$calls")" -eq 1 ]] || fail "expected single busctl call for repeated on:" "$(cat "$calls")"

    run env PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" STATE_FILE="$state" CALLS_FILE="$calls" \
        "$REPO/home/.local/libexec/hal/battery-care" off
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
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local rundir="$BATS_TEST_TMPDIR/run"
    local state="$BATS_TEST_TMPDIR/state"
    mkdir -p "$fakebin" "$rundir" "$state"

    cat >"$fakebin/hyprpicker" <<'EOF'
#!/usr/bin/env bash
printf '%d\n' "$$" >>"$STATE_DIR/picker_pids"
exec sleep 30
EOF
    cat >"$fakebin/hyprctl" <<'EOF'
#!/usr/bin/env bash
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
    cat >"$fakebin/slurp" <<'EOF'
#!/usr/bin/env bash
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
    chmod +x "$fakebin"/*

    # 1. Success: waits until hyprpicker layer maps and leaves hyprpicker alive for grim.
    run env PATH="$fakebin:$PATH" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/empty-cfg" XDG_RUNTIME_DIR="$rundir" \
        STATE_DIR="$state" FAKE_SLURP_MODE=ok \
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
    rm -f "$state"/*
    run env PATH="$fakebin:$PATH" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/empty-cfg" XDG_RUNTIME_DIR="$rundir" \
        STATE_DIR="$state" FAKE_SLURP_MODE=cancel \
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
    rm -f "$state"/*
    run env PATH="$fakebin:$PATH" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/empty-cfg" XDG_RUNTIME_DIR="$rundir" \
        STATE_DIR="$state" FAKE_SLURP_MODE=restart \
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
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    local log="$BATS_TEST_TMPDIR/events.log"
    local clip="$BATS_TEST_TMPDIR/clip.out"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"

    cat >"$fakebin/hyprpicker" <<'EOF'
#!/usr/bin/env bash
printf '%d\n' "$$" >"$XDG_RUNTIME_DIR/test_picker.pid"
exec sleep 30
EOF
    cat >"$fakebin/hyprctl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
layers) echo '{"eDP-1":{"levels":{"3":[{"namespace":"hyprpicker"}]}}}' ;;
*) echo '[]' ;;
esac
EOF
    cat >"$fakebin/slurp" <<'EOF'
#!/usr/bin/env bash
echo "10,20 100x200"
EOF
    cat >"$fakebin/grim" <<'EOF'
#!/usr/bin/env bash
pid=$(<"$XDG_RUNTIME_DIR/test_picker.pid")
state=$(kill -0 "$pid" 2>/dev/null && echo alive || echo dead)
printf 'grim:%s\n' "$state" >>"$EVENT_LOG"
out="${@: -1}"
printf 'PNG' >"$out"
EOF
    cat >"$fakebin/tesseract" <<'EOF'
#!/usr/bin/env bash
pid=$(<"$XDG_RUNTIME_DIR/test_picker.pid")
state=$(kill -0 "$pid" 2>/dev/null && echo alive || echo dead)
printf 'tesseract:%s\n' "$state" >>"$EVENT_LOG"
echo "hello frozen world"
EOF
    cat >"$fakebin/wl-copy" <<'EOF'
#!/usr/bin/env bash
cat >"$CLIP_OUT"
EOF
    cat >"$fakebin/notify-send" <<'EOF'
#!/usr/bin/env bash
pid=$(<"$XDG_RUNTIME_DIR/test_picker.pid")
state=$(kill -0 "$pid" 2>/dev/null && echo alive || echo dead)
printf 'notify:%s\n' "$state" >>"$EVENT_LOG"
EOF
    cat >"$fakebin/canberra-gtk-play" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$fakebin"/*

    : >"$log"
    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/empty-cfg" \
        XDG_RUNTIME_DIR="$rundir" EVENT_LOG="$log" CLIP_OUT="$clip" \
        "$REPO/home/.local/libexec/hal/screenshot" region
    assert_status 0
    [[ "$(cat "$log")" == $'grim:alive\nnotify:dead' ]] || fail "screenshot did not keep freeze across grim and release before notify:" "$(cat "$log")"

    : >"$log"
    : >"$clip"
    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/empty-cfg" \
        XDG_RUNTIME_DIR="$rundir" EVENT_LOG="$log" CLIP_OUT="$clip" \
        "$REPO/home/.local/libexec/hal/ocr"
    assert_status 0
    [[ "$(cat "$log")" == $'grim:alive\ntesseract:dead\nnotify:dead' ]] || fail "ocr did not keep freeze across grim and release before tesseract:" "$(cat "$log")"
    [[ "$(cat "$clip")" == "hello frozen world" ]] || fail "ocr did not copy recognized text:" "$(cat "$clip")"
}

@test "timer stop closes notification even when unit deletes RING on SIGTERM" {
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local rundir="$BATS_TEST_TMPDIR/run"
    local calls="$BATS_TEST_TMPDIR/gdbus.log"
    mkdir -p "$fakebin" "$rundir"
    printf '42\n' >"$rundir/timer-ring"

    cat >"$fakebin/systemctl" <<'EOF'
#!/usr/bin/env bash
# Simulate stop_loop deleting timer-ring upon SIGTERM.
rm -f "$XDG_RUNTIME_DIR/timer-ring"
EOF
    cat >"$fakebin/gdbus" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$CALLS_FILE"
EOF
    chmod +x "$fakebin"/*

    run env PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" CALLS_FILE="$calls" \
        "$REPO/home/.local/libexec/hal/timer" stop
    assert_status 0
    grep -q "CloseNotification 42" "$calls" || fail "timer stop missed CloseNotification 42:" "$(cat "$calls" 2>/dev/null || echo empty)"
}

@test "awake-toggle resets failed unit before starting" {
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local rundir="$BATS_TEST_TMPDIR/run"
    local log="$BATS_TEST_TMPDIR/cmds.log"
    mkdir -p "$fakebin" "$rundir"

    cat >"$fakebin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$LOG_FILE"
[[ "$2" == "is-active" ]] && exit 3
exit 0
EOF
    cat >"$fakebin/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf 'systemd-run %s\n' "$*" >>"$LOG_FILE"
EOF
    chmod +x "$fakebin"/*

    run env PATH="$fakebin:$PATH" XDG_RUNTIME_DIR="$rundir" LOG_FILE="$log" \
        "$REPO/home/.local/libexec/hal/awake-toggle"
    assert_status 0
    grep -q "systemctl --user reset-failed awake-inhibit.service" "$log" || fail "missing reset-failed:" "$(cat "$log")"
}

@test "screenshot disables satty notifications and re-notifies with full-res file only when edited" {
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    local satty_log="$BATS_TEST_TMPDIR/satty.log"
    local notify_log="$BATS_TEST_TMPDIR/notify.log"
    local clip_log="$BATS_TEST_TMPDIR/clip.log"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"

    printf '#!/usr/bin/env bash\nexit 0\n' >"$fakebin/canberra-gtk-play"
    printf '#!/usr/bin/env bash\necho "[]"\n' >"$fakebin/hyprctl"
    cat >"$fakebin/grim" <<'EOF'
#!/usr/bin/env bash
printf 'original-png' >"${@: -1}"
EOF
    cat >"$fakebin/wl-copy" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$(cat)" >>"$CLIP_LOG"
EOF
    cat >"$fakebin/notify-send" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$NOTIFY_LOG"
[[ "$*" == *"Captured"* ]] && echo "edit"
exit 0
EOF
    cat >"$fakebin/satty" <<'EOF'
#!/usr/bin/env bash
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
    chmod +x "$fakebin"/*

    # 1. Edited in satty: disables satty notifications, re-copies edited PNG, sends full-res Edited notification.
    : >"$satty_log"
    : >"$notify_log"
    : >"$clip_log"
    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" XDG_RUNTIME_DIR="$rundir" \
        SATTY_LOG="$satty_log" NOTIFY_LOG="$notify_log" CLIP_LOG="$clip_log" FAKE_EDIT=1 \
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
    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" XDG_RUNTIME_DIR="$rundir" \
        SATTY_LOG="$satty_log" NOTIFY_LOG="$notify_log" CLIP_LOG="$clip_log" FAKE_EDIT=0 \
        "$REPO/home/.local/libexec/hal/screenshot" fullscreen
    assert_status 0
    [[ "$(wc -l <"$notify_log")" -eq 1 ]] || fail "unexpected Edited notification on unchanged file:" "$(cat "$notify_log")"
    [[ "$(cat "$clip_log")" == "original-png" ]] || fail "unexpected second wl-copy on unchanged file:" "$(cat "$clip_log")"
}

@test "dictation ignores stale watcher --pid stop/cancel for a newer recording" {
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    mkdir -p "$fakehome/.local/lib/dotfiles" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"

    sleep 30 </dev/null >/dev/null 2>&1 3>&- &
    local new_pid=$!
    printf '%s\n' "$new_pid" >"$rundir/dictation.pid"
    printf 'recording\n' >"$rundir/dictation"

    # A stale watcher firing stop/cancel for an old PID must leave the newer recording untouched.
    run env HOME="$fakehome" XDG_RUNTIME_DIR="$rundir" \
        "$REPO/home/.local/libexec/hal/dictation" cancel --pid 999999
    assert_status 0
    kill -0 "$new_pid" 2>/dev/null || fail "stale cancel --pid killed newer recording"
    [[ "$(cat "$rundir/dictation.pid")" == "$new_pid" ]] || fail "stale cancel --pid removed newer PID file"
    [[ ! -e "$rundir/dictation_cancelled" ]] || fail "stale cancel --pid wrote CANCELLED marker"

    run env HOME="$fakehome" XDG_RUNTIME_DIR="$rundir" \
        "$REPO/home/.local/libexec/hal/dictation" stop --pid 999999
    assert_status 0
    kill -0 "$new_pid" 2>/dev/null || fail "stale stop --pid killed newer recording"
    kill "$new_pid" 2>/dev/null || true
    wait "$new_pid" 2>/dev/null || true
}

@test "record-screen serializes concurrent stop calls and claims REC_PID_FILE once" {
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    local notify_log="$BATS_TEST_TMPDIR/notify.log"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$BATS_TEST_TMPDIR/cfg/ui" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"
    cp "$REPO/home/.config/ui/ui.sh" "$BATS_TEST_TMPDIR/cfg/ui/ui.sh"
    printf 'mp4-data' >"$BATS_TEST_TMPDIR/clip.mp4"

    printf '#!/usr/bin/env bash\nexit 0\n' >"$fakebin/canberra-gtk-play"
    printf '#!/usr/bin/env bash\nexit 1\n' >"$fakebin/pkill"
    printf '#!/usr/bin/env bash\nexit 1\n' >"$fakebin/pgrep"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"$NOTIFY_LOG"\n' >"$fakebin/notify-send"
    chmod +x "$fakebin"/*

    sleep 30 </dev/null >/dev/null 2>&1 3>&- &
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
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    local notify_log="$BATS_TEST_TMPDIR/notify.log"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$BATS_TEST_TMPDIR/cfg/ui" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"
    cp "$REPO/home/.config/ui/ui.sh" "$BATS_TEST_TMPDIR/cfg/ui/ui.sh"

    printf '#!/usr/bin/env bash\nexit 0\n' >"$fakebin/canberra-gtk-play"
    printf '#!/usr/bin/env bash\nexit 1\n' >"$fakebin/pgrep"
    printf '#!/usr/bin/env bash\nexit 1\n' >"$fakebin/pactl"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"$NOTIFY_LOG"\n' >"$fakebin/notify-send"
    cat >"$fakebin/gpu-screen-recorder" <<'EOF'
#!/usr/bin/env bash
if [[ "${FAKE_GSR_MODE:-}" == cancel ]]; then
    echo "gsr_capture_portal_setup: desktop portal capture failed. It seems like desktop portal capture was canceled by the user." >&2
    exit 1
fi
echo "gsr error: encoder init failed" >&2
exit 1
EOF
    chmod +x "$fakebin"/*

    run env HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" XDG_RUNTIME_DIR="$rundir" \
        bash -c '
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

    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" \
        XDG_RUNTIME_DIR="$rundir" NOTIFY_LOG="$notify_log" FAKE_GSR_MODE=cancel \
        "$REPO/home/.local/libexec/hal/record-screen" --custom --no-audio --no-delay
    assert_status 0
    [[ ! -s "$notify_log" ]] || fail "portal cancel should not notify error:" "$(cat "$notify_log")"

    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" \
        XDG_RUNTIME_DIR="$rundir" NOTIFY_LOG="$notify_log" FAKE_GSR_MODE=fail \
        "$REPO/home/.local/libexec/hal/record-screen" --custom --no-audio --no-delay
    assert_status 1
    grep -q "encoder init failed" "$notify_log" || fail "portal failure did not surface log error:" "$(cat "$notify_log")"
}

@test "timer serializes concurrent starts and screenshot/ocr share slurp.lock" {
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    local log="$BATS_TEST_TMPDIR/timer.log"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"

    cat >"$fakebin/systemctl" <<'EOF'
#!/usr/bin/env bash
sleep 0.05
exit 0
EOF
    cat >"$fakebin/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$TIMER_LOG"
EOF
    cat >"$fakebin/slurp" <<'EOF'
#!/usr/bin/env bash
printf 'slurp-ran\n' >>"$TIMER_LOG"
exit 1
EOF
    chmod +x "$fakebin"/*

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
    mkdir -p "$fakehome" "$fakebin"
    : >"$calls"

    run_self() {
        (cd "$BATS_TEST_TMPDIR" && env PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" \
            XDG_STATE_HOME="$BATS_TEST_TMPDIR/state" XDG_DATA_HOME="$fakehome/.local/share" \
            HYPRLAND_INSTANCE_SIGNATURE="test-sig" "$fakehome/.local/bin/hal" update --self)
    }

    git init --bare --initial-branch=main "$origin" >/dev/null
    git clone -q "$origin" "$work"
    git -C "$work" config user.email "test@example.com"
    git -C "$work" config user.name "Test"
    git -C "$work" config core.hooksPath /dev/null
    mkdir -p "$work/home/.local/bin" "$work/home/.local/lib/dotfiles" "$work/home/.local/libexec/hal" \
        "$work/home/.config/hypr" "$work/home/.config/quickshell" "$work/install"
    printf '0.3.0\n' >"$work/VERSION"
    printf 'pkg-a\n' >"$work/packages.txt"
    cp "$REPO/.stowrc" "$work/.stowrc"
    cp "$REPO/home/.local/bin/hal" "$work/home/.local/bin/hal"
    cp "$REPO/home/.local/lib/dotfiles/"{common,tasks,hal-update}.sh "$work/home/.local/lib/dotfiles/"
    cp "$REPO/home/.local/libexec/hal/sysupdate" "$work/home/.local/libexec/hal/sysupdate"
    printf '#!/usr/bin/env bash\nprintf "system.sh %%s\\n" "$*" >>"%s"\n' "$calls" >"$work/install/system.sh"
    chmod +x "$work/install/system.sh" "$work/home/.local/bin/hal" "$work/home/.local/libexec/hal/sysupdate"
    git -C "$work" add -A && git -C "$work" commit -q -m "hal: initial" && git -C "$work" push -q -u origin main

    git clone -q "$origin" "$live"
    git -C "$live" config user.email "test@example.com"
    git -C "$live" config user.name "Test"
    git -C "$live" config core.hooksPath /dev/null
    stow --target "$fakehome" -d "$live" home

    printf '#!/usr/bin/env bash\n[[ "$1" == "-n" ]] && shift\n[[ "$1" == "true" ]] && exit 0\n[[ "$1" == "env" ]] && shift\nwhile [[ "${1:-}" == *=* ]]; do export "$1"; shift; done\nexec "$@"\n' >"$fakebin/sudo"
    printf '#!/usr/bin/env bash\n[[ "$1" == "reload" ]] && printf "hyprctl reload\\n" >>"%s"\nexit 0\n' "$calls" >"$fakebin/hyprctl"
    printf '#!/usr/bin/env bash\n[[ "$*" == *"restart quickshell.service"* ]] && printf "restart quickshell\\n" >>"%s"\nexit 0\n' "$calls" >"$fakebin/systemctl"
    chmod +x "$fakebin"/{sudo,hyprctl,systemctl}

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
    grep -q "system.sh --user .* --no-upgrade --no-autologin" "$calls" || fail "system.sh skipped"
    grep -q "hyprctl reload" "$calls" || fail "hyprctl reload skipped"
    grep -q "restart quickshell" "$calls" || fail "quickshell restart skipped"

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
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    local args_log="$BATS_TEST_TMPDIR/gsr.args"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$fakehome/Videos/Recordings" "$BATS_TEST_TMPDIR/cfg/ui" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"
    cp "$REPO/home/.config/ui/ui.sh" "$BATS_TEST_TMPDIR/cfg/ui/ui.sh"

    cat >"$fakebin/gpu-screen-recorder" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >"$args_log"
exec sleep 10 </dev/null >/dev/null 2>&1 3>&-
EOF
    cat >"$fakebin/gsr-cli" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    cat >"$fakebin/pactl" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    cat >"$fakebin/notify-send" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$fakebin"/{gpu-screen-recorder,gsr-cli,pactl,notify-send}

    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/cfg" XDG_RUNTIME_DIR="$rundir" \
        "$REPO/home/.local/libexec/hal/record-screen" --region=640x360+100+200 --no-delay --no-audio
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
    printf '#!/usr/bin/env bash\ntouch "%s"\nexit 0\n' "$called" >"$fakebin/sudo"
    printf '#!/usr/bin/env bash\nexit 1\n' >"$fakebin/pgrep"
    chmod +x "$fakebin"/{sudo,pgrep}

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
    local fakebin="$BATS_TEST_TMPDIR/bin"
    local fakehome="$BATS_TEST_TMPDIR/home"
    local rundir="$BATS_TEST_TMPDIR/run"
    local hypr_log="$BATS_TEST_TMPDIR/hypr.log"
    local clip_log="$BATS_TEST_TMPDIR/clip.log"
    mkdir -p "$fakebin" "$fakehome/.local/lib/dotfiles" "$fakehome/.local/libexec/hal" "$rundir"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"
    cp "$REPO/home/.local/libexec/hal/dictation" "$fakehome/.local/libexec/hal/dictation"
    chmod +x "$fakehome/.local/libexec/hal/dictation"

    cat >"$fakebin/onnx-asr" <<'EOF'
#!/usr/bin/env bash
echo "hello world"
EOF
    cat >"$fakebin/sox" <<'EOF'
#!/usr/bin/env bash
cp "$1" "$6"
EOF
    cat >"$fakebin/hyprctl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$hypr_log"
EOF
    cat >"$fakehome/.local/libexec/hal/clipboard" <<EOF
#!/usr/bin/env bash
cat >"$clip_log"
EOF
    cat >"$fakehome/.local/lib/dotfiles/dictation-model.py" <<'EOF'
import sys
sys.exit(1)
EOF
    chmod +x "$fakebin"/{onnx-asr,sox,hyprctl} "$fakehome/.local/libexec/hal/clipboard"

    # Seed a recording state + >=8KB audio file, then run `dictation stop` (second Super+D press).
    printf 'recording\n' >"$rundir/dictation"
    printf '1 0.5\n' >"$rundir/dictation_bands"
    dd if=/dev/zero of="$rundir/dictation_raw.wav" bs=1024 count=10 2>/dev/null

    run env HOME="$fakehome" PATH="$fakebin:/usr/bin:/bin" XDG_RUNTIME_DIR="$rundir" \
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

    printf '#!/usr/bin/env bash\nprintf "hyprctl %%s\\n" "$*" >>"%s"\nexit 0\n' "$calls" >"$fakebin/hyprctl"
    chmod +x "$fakebin/hyprctl"

    # 1. Clean swap A -> B pauses Hyprland autoreload and links B's hyprland.lua.
    run env PATH="$fakebin:/usr/bin:/bin" HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" \
        HYPRLAND_INSTANCE_SIGNATURE="test-sig" \
        bash -c 'set -euo pipefail; source "$1/home/.local/lib/dotfiles/hal-update.sh"; hal_swap_home "$2"' _ "$REPO" "$repo_b"
    assert_status 0
    [[ "$(readlink -f "$fakehome/.config/hypr/hyprland.lua")" == "$repo_b/home/.config/hypr/hyprland.lua" ]] || fail "did not swap to repo_b"
    grep -q "disable_autoreload = true" "$calls" || fail "did not pause Hyprland autoreload before swap"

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
    cat >"$fakebin/busctl" <<'SH'
#!/usr/bin/env bash
printf 's "%s"\n' "${FAKE_BLOCK_INHIBITED:-}"
SH
    cat >"$fakebin/systemctl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$log"
SH
    chmod +x "$fakebin/busctl" "$fakebin/systemctl"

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
