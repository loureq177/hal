#!/usr/bin/env bats
# Concurrency and signal (SIGTERM/SIGHUP) stress tests across hal's scripts,
# file writers, stow swap, CommandRunner/CommandQueue, and Settings.refresh.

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

setup_stress_env() {
    fakebin="$BATS_TEST_TMPDIR/bin"
    rundir="$BATS_TEST_TMPDIR/run"
    fakehome="$BATS_TEST_TMPDIR/home"
    cfg="$BATS_TEST_TMPDIR/cfg"
    state="$BATS_TEST_TMPDIR/state"
    mkdir -p "$fakebin" "$rundir" "$fakehome/.local/lib/dotfiles" "$cfg" "$state"
    cp "$REPO/home/.local/lib/dotfiles/capture.sh" "$fakehome/.local/lib/dotfiles/capture.sh"
    cp "$REPO/home/.local/lib/dotfiles/hal-update.sh" "$fakehome/.local/lib/dotfiles/hal-update.sh"
    cp "$REPO/home/.local/lib/dotfiles/common.sh" "$fakehome/.local/lib/dotfiles/common.sh"
    cp -r "$REPO/home/.config/ui" "$cfg/ui"
    mkdir -p "$cfg/apps" "$cfg/quickshell"
    cp "$REPO/home/.config/apps/catalog.toml" "$cfg/apps/catalog.toml"
}

assert_lock_free() {
    local lock_file="$1"
    [[ -f "$lock_file" ]] || return 0
    flock -n "$lock_file" true || fail "lock still held after teardown: $lock_file"
}

pid_alive() {
    kill -0 "$1" 2>/dev/null || return 1
    local stat=""
    read -r stat <"/proc/$1/stat" 2>/dev/null || return 1
    [[ "${stat##*) }" != Z* ]]
}

@test "concurrency: apply-ui 8-way parallel + SIGTERM/SIGHUP preserves atomic TOML/JSON/Lua" {
    need luac
    setup_stress_env
    local -a pids=()
    local themes=(catppuccin dracula github-dark gruvbox-dark nord tokyo-night rose-pine kanagawa)
    local i
    for i in $(seq 0 7); do
        HOME="$fakehome" XDG_CONFIG_HOME="$cfg" XDG_STATE_HOME="$state" XDG_RUNTIME_DIR="$rundir" \
            python3 "$REPO/home/.local/libexec/hal/apply-ui" --set="theme.name=${themes[$i]}" --no-reload \
            >"$BATS_TEST_TMPDIR/ui-$i.out" 2>"$BATS_TEST_TMPDIR/ui-$i.err" &
        pids+=("$!")
    done
    sleep 0.04
    kill -TERM "${pids[2]}" 2>/dev/null || true
    kill -HUP "${pids[5]}" 2>/dev/null || true
    for pid in "${pids[@]}"; do
        wait "$pid" 2>/dev/null || true
    done

    # One final clean run must succeed cleanly without lock contention.
    run env HOME="$fakehome" XDG_CONFIG_HOME="$cfg" XDG_STATE_HOME="$state" XDG_RUNTIME_DIR="$rundir" \
        python3 "$REPO/home/.local/libexec/hal/apply-ui" --set=theme.name=catppuccin --no-reload
    assert_status 0

    python3 - "$cfg" "$state" <<'EOF'
import json, pathlib, sys, tomllib
cfg, state = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
tomllib.loads((cfg / "ui/ui.toml").read_text(encoding="utf-8"))
ui_json = json.loads((cfg / "quickshell/ui.json").read_text(encoding="utf-8"))
assert ui_json["theme"]["name"] == "catppuccin", ui_json["theme"]
before = state / "hal/ui-before.json"
if before.is_file():
    json.loads(before.read_text(encoding="utf-8"))
EOF
    luac -p "$cfg/hypr/ui.lua"
    assert_lock_free "$state/hal/apply-ui.lock"
}

@test "concurrency: apply-apps 8-way parallel + SIGTERM/SIGHUP preserves atomic TOML/Lua" {
    need luac
    setup_stress_env
    local -a pids=()
    local i
    for i in $(seq 0 7); do
        HOME="$fakehome" XDG_CONFIG_HOME="$cfg" XDG_STATE_HOME="$state" XDG_RUNTIME_DIR="$rundir" \
            python3 "$REPO/home/.local/libexec/hal/apply-apps" --no-reload \
            >"$BATS_TEST_TMPDIR/apps-$i.out" 2>"$BATS_TEST_TMPDIR/apps-$i.err" &
        pids+=("$!")
    done
    sleep 0.03
    kill -TERM "${pids[1]}" 2>/dev/null || true
    kill -HUP "${pids[6]}" 2>/dev/null || true
    for pid in "${pids[@]}"; do
        wait "$pid" 2>/dev/null || true
    done

    run env HOME="$fakehome" XDG_CONFIG_HOME="$cfg" XDG_STATE_HOME="$state" XDG_RUNTIME_DIR="$rundir" \
        python3 "$REPO/home/.local/libexec/hal/apply-apps" --no-reload
    assert_status 0

    python3 - "$cfg" <<'EOF'
import pathlib, sys, tomllib
cfg = pathlib.Path(sys.argv[1])
tomllib.loads((cfg / "apps/apps.toml").read_text(encoding="utf-8"))
EOF
    luac -p "$cfg/apps/apps.lua"
    assert_lock_free "$cfg/apps/.apply-apps.lock"
}

@test "concurrency: timer 8-way parallel + SIGTERM/SIGHUP keeps atomic state and clean lock" {
    setup_stress_env
    make_stub "$fakebin" systemctl 'sleep 0.02; exit 0'
    make_stub "$fakebin" systemd-run 'sleep 0.02; exit 0'
    make_stub "$fakebin" gdbus 'exit 0'

    local -a pids=()
    local specs=(5m 10m 15m stop 20m 30s stop 25m)
    local i
    for i in $(seq 0 7); do
        PATH="$fakebin:$PATH" HOME="$fakehome" XDG_RUNTIME_DIR="$rundir" \
            "$REPO/home/.local/libexec/hal/timer" "${specs[$i]}" \
            >"$BATS_TEST_TMPDIR/tm-$i.out" 2>"$BATS_TEST_TMPDIR/tm-$i.err" &
        pids+=("$!")
    done
    sleep 0.03
    kill -TERM "${pids[2]}" 2>/dev/null || true
    kill -HUP "${pids[4]}" 2>/dev/null || true
    for pid in "${pids[@]}"; do
        wait "$pid" 2>/dev/null || true
    done

    # No unbound-variable errors in any worker stderr.
    if grep -q "unbound variable" "$BATS_TEST_TMPDIR"/tm-*.err 2>/dev/null; then
        fail "timer hit unbound variable:" "$(cat "$BATS_TEST_TMPDIR"/tm-*.err)"
    fi
    if [[ -f "$rundir/timer" ]]; then
        local content
        content=$(cat "$rundir/timer")
        [[ "$content" =~ ^[0-9]+[[:space:]][0-9]+$ ]] || fail "corrupted timer state file: $content"
    fi
    # Clean stop removes state/ring files and lock is free.
    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_RUNTIME_DIR="$rundir" \
        "$REPO/home/.local/libexec/hal/timer" stop
    assert_status 0
    [[ ! -e "$rundir/timer" && ! -e "$rundir/timer-ring" ]]
    assert_lock_free "$rundir/timer.lock"
}

@test "concurrency: dictation 8-way parallel + SIGTERM/SIGHUP leaves no unbound locals or orphan PIDs" {
    setup_stress_env
    local model_dir="$BATS_TEST_TMPDIR/data/hal/dictation"
    mkdir -p "$model_dir"
    printf 'fake-gguf-payload' >"$model_dir/cohere-transcribe-2.0-nano-Q8_0.gguf"
    local fake_py="$fakebin/fake-dict-python"
    make_stub "$fakebin" fake-dict-python '
        case "$2" in
        ask|transcribe) sleep 0.15; echo "hello world" ;;
        *) exit 0 ;;
        esac
    '
    local pw_log="$BATS_TEST_TMPDIR/pw.pids"
    make_stub "$fakebin" pw-record "
        printf '%d\n' \"\$\$\" >>\"$pw_log\"
        out=\"\${@: -1}\"
        dd if=/dev/zero of=\"\$out\" bs=1024 count=16 2>/dev/null
        exec python3 -c 'import signal, sys, time; signal.signal(signal.SIGINT, lambda *a: sys.exit(0)); time.sleep(30)'
    "
    make_stub "$fakebin" sox 'cp "$1" "$6" 2>/dev/null || true'
    make_stub "$fakebin" hyprctl 'exit 0'
    make_stub "$fakebin" notify-send 'exit 0'
    make_stub "$fakebin" wpctl 'echo "Volume: 1.00"'
    make_stub "$fakebin" playerctl 'exit 0'
    make_stub "$fakebin" wl-copy 'exit 0'
    make_stub "$fakebin" wl-paste 'exit 0'

    local -a pids=()
    local actions=("" "" stop "" cancel "" stop cancel)
    local i
    for i in $(seq 0 7); do
        PATH="$fakebin:$PATH" HOME="$fakehome" XDG_RUNTIME_DIR="$rundir" \
            XDG_DATA_HOME="$BATS_TEST_TMPDIR/data" DICTATION_PYTHON="$fake_py" \
            "$REPO/home/.local/libexec/hal/dictation" ${actions[$i]:+"${actions[$i]}"} \
            >"$BATS_TEST_TMPDIR/dict-$i.out" 2>"$BATS_TEST_TMPDIR/dict-$i.err" &
        pids+=("$!")
    done
    sleep 0.08
    kill -TERM "${pids[2]}" 2>/dev/null || true
    kill -HUP "${pids[6]}" 2>/dev/null || true
    for pid in "${pids[@]}"; do
        wait "$pid" 2>/dev/null || true
    done

    # Explicit final cancel must tear down any surviving recording cleanly.
    run env PATH="$fakebin:$PATH" HOME="$fakehome" XDG_RUNTIME_DIR="$rundir" \
        XDG_DATA_HOME="$BATS_TEST_TMPDIR/data" DICTATION_PYTHON="$fake_py" \
        "$REPO/home/.local/libexec/hal/dictation" cancel
    assert_status 0

    if grep -q "unbound variable" "$BATS_TEST_TMPDIR"/dict-*.err 2>/dev/null; then
        fail "dictation hit unbound variable:" "$(cat "$BATS_TEST_TMPDIR"/dict-*.err)"
    fi
    if [[ -f "$pw_log" ]]; then
        while IFS= read -r p; do
            [[ -n "$p" ]] || continue
            ! pid_alive "$p" || { kill -9 "$p" 2>/dev/null || true; fail "orphaned pw-record pid $p"; }
        done <"$pw_log"
    fi
    [[ ! -e "$rundir/dictation.pid" && ! -e "$rundir/dictation" ]]
    [[ -z "$(find "$rundir" -maxdepth 1 -name 'dictation_raw.*.wav' -o -name 'dictation_clean.*.wav')" ]]
    assert_lock_free "$rundir/dictation.lock"
}

@test "concurrency: record-screen 8-way parallel + SIGTERM/SIGHUP preserves atomic JSON and clean PID claim" {
    need jq
    setup_stress_env
    local gsr_log="$BATS_TEST_TMPDIR/gsr.pids"
    make_stub "$fakebin" hyprctl '
        case "$1" in
        monitors) echo "[{\"name\":\"HEADLESS-1\",\"x\":0,\"y\":0,\"width\":1920,\"height\":1080,\"scale\":1,\"transform\":0,\"focused\":true,\"activeWorkspace\":{\"id\":1}}]" ;;
        workspaces) echo "[{\"id\":1,\"hasfullscreen\":false}]" ;;
        *) echo "[]" ;;
        esac
    '
    make_stub "$fakebin" notify-send 'exit 0'
    make_stub "$fakebin" wpctl 'echo "Volume: 1.00"'
    make_stub "$fakebin" pactl 'exit 0'
    make_stub "$fakebin" gpu-screen-recorder "printf '%d\n' \"\$\$\" >>\"$gsr_log\"; exec sleep 30"

    # Seed a running fake recorder PID (reaped by subshell so zombies don't fool kill -0).
    local fake_rec_file="$BATS_TEST_TMPDIR/fake_rec.pid"
    (
        sleep 5 &
        printf '%d\n' "$!" >"$fake_rec_file"
        wait "$!" 2>/dev/null || true
    ) >/dev/null 2>&1 &
    local fake_rec_reaper=$!
    for _ in $(seq 1 50); do [[ -s "$fake_rec_file" ]] && break; sleep 0.01; done
    local fake_rec
    fake_rec=$(<"$fake_rec_file")
    printf '%d\n' "$fake_rec" >"$rundir/recording.pid"
    printf '%s\n' "$BATS_TEST_TMPDIR/out.mp4" >"$rundir/recording_status"
    printf '{"audio":true,"mic":false,"cam":false}\n' >"$rundir/recording_state"

    local -a pids=()
    local cmds=("set audio on" "set mic on" "stop" "set audio off" "stop" "set mic off" "stop" "set cam off")
    local i
    for i in $(seq 0 7); do
        # shellcheck disable=SC2086
        PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$cfg" XDG_RUNTIME_DIR="$rundir" \
            "$REPO/home/.local/libexec/hal/record-screen" ${cmds[$i]} \
            >"$BATS_TEST_TMPDIR/rec-$i.out" 2>"$BATS_TEST_TMPDIR/rec-$i.err" &
        pids+=("$!")
    done
    sleep 0.03
    kill -TERM "${pids[1]}" 2>/dev/null || true
    kill -HUP "${pids[5]}" 2>/dev/null || true
    for pid in "${pids[@]}"; do
        wait "$pid" 2>/dev/null || true
    done

    if grep -q "unbound variable" "$BATS_TEST_TMPDIR"/rec-*.err 2>/dev/null; then
        fail "record-screen hit unbound variable:" "$(cat "$BATS_TEST_TMPDIR"/rec-*.err)"
    fi
    wait "$fake_rec_reaper" 2>/dev/null || true
    ! pid_alive "$fake_rec" || { kill -9 "$fake_rec" 2>/dev/null || true; fail "fake recorder pid $fake_rec survived stop"; }
    [[ ! -e "$rundir/recording.pid" ]]
    if [[ -f "$rundir/recording_state" ]]; then
        jq . "$rundir/recording_state" >/dev/null || fail "corrupted recording_state JSON"
    fi
    assert_lock_free "$rundir/record_ctrl.lock"
}

@test "concurrency: screenshot 8-way parallel + SIGTERM/SIGHUP leaves no orphan hyprpicker or temp files" {
    setup_stress_env
    local picker_log="$BATS_TEST_TMPDIR/picker.pids"
    make_stub "$fakebin" hyprpicker "printf '%d\n' \"\$\$\" >>\"$picker_log\"; exec sleep 30"
    make_stub "$fakebin" hyprctl '
        case "$1" in
        layers) echo "{\"HEADLESS-1\":{\"levels\":{\"3\":[{\"namespace\":\"hyprpicker\"}]}}}" ;;
        monitors) echo "[{\"name\":\"HEADLESS-1\",\"x\":0,\"y\":0,\"width\":1920,\"height\":1080,\"scale\":1,\"transform\":0,\"focused\":true,\"activeWorkspace\":{\"name\":\"1\"},\"specialWorkspace\":{\"name\":\"\"}}]" ;;
        *) echo "[]" ;;
        esac
    '
    make_stub "$fakebin" slurp 'sleep 0.25; echo "10,20 100x100"'
    make_stub "$fakebin" grim 'printf "PNG" >"${@: -1}"'
    make_stub "$fakebin" wl-copy 'exit 0'
    make_stub "$fakebin" notify-send 'exit 0'
    make_stub "$fakebin" gdbus 'exit 0'
    make_stub "$fakebin" canberra-gtk-play 'exit 0'

    local sig
    for sig in TERM HUP; do
        : >"$picker_log"
        local -a pids=()
        local i
        for i in $(seq 0 7); do
            PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$cfg" XDG_RUNTIME_DIR="$rundir" \
                "$REPO/home/.local/libexec/hal/screenshot" region \
                >"$BATS_TEST_TMPDIR/ss-$sig-$i.out" 2>"$BATS_TEST_TMPDIR/ss-$sig-$i.err" &
            pids+=("$!")
        done
        for _ in $(seq 1 40); do [[ -s "$picker_log" ]] && break; sleep 0.02; done
        [[ -s "$picker_log" ]] || fail "screenshot ($sig) never spawned hyprpicker"
        for pid in "${pids[@]}"; do
            kill -s "$sig" "$pid" 2>/dev/null || true
        done
        for pid in "${pids[@]}"; do
            wait "$pid" 2>/dev/null || true
        done
        if grep -q "unbound variable" "$BATS_TEST_TMPDIR"/ss-"$sig"-*.err 2>/dev/null; then
            fail "screenshot ($sig) hit unbound variable:" "$(cat "$BATS_TEST_TMPDIR"/ss-"$sig"-*.err)"
        fi
        while IFS= read -r p; do
            [[ -n "$p" ]] || continue
            ! pid_alive "$p" || { kill -9 "$p" 2>/dev/null || true; fail "screenshot ($sig) leaked hyprpicker pid $p"; }
        done <"$picker_log"
        [[ -z "$(find "$rundir" -maxdepth 1 -name 'pick_region.*')" ]] || fail "screenshot ($sig) leaked pick_region temp file"
        assert_lock_free "$rundir/slurp.lock"
    done
}

@test "concurrency: ocr 8-way parallel + SIGTERM/SIGHUP leaves no orphan hyprpicker or temp PNGs" {
    setup_stress_env
    local picker_log="$BATS_TEST_TMPDIR/ocr-picker.pids"
    make_stub "$fakebin" hyprpicker "printf '%d\n' \"\$\$\" >>\"$picker_log\"; exec sleep 30"
    make_stub "$fakebin" hyprctl '
        case "$1" in
        layers) echo "{\"HEADLESS-1\":{\"levels\":{\"3\":[{\"namespace\":\"hyprpicker\"}]}}}" ;;
        *) echo "[]" ;;
        esac
    '
    make_stub "$fakebin" slurp 'sleep 0.2; echo "10,20 120x80"'
    make_stub "$fakebin" grim 'printf "PNG" >"${@: -1}"'
    make_stub "$fakebin" tesseract 'sleep 0.15; echo "detected text"'
    make_stub "$fakebin" wl-copy 'exit 0'
    make_stub "$fakebin" notify-send 'exit 0'
    make_stub "$fakebin" canberra-gtk-play 'exit 0'

    local sig
    for sig in TERM HUP; do
        : >"$picker_log"
        local -a pids=()
        local i
        for i in $(seq 0 7); do
            PATH="$fakebin:$PATH" HOME="$fakehome" XDG_CONFIG_HOME="$cfg" XDG_RUNTIME_DIR="$rundir" \
                "$REPO/home/.local/libexec/hal/ocr" \
                >"$BATS_TEST_TMPDIR/ocr-$sig-$i.out" 2>"$BATS_TEST_TMPDIR/ocr-$sig-$i.err" &
            pids+=("$!")
        done
        for _ in $(seq 1 40); do [[ -s "$picker_log" ]] && break; sleep 0.02; done
        [[ -s "$picker_log" ]] || fail "ocr ($sig) never spawned hyprpicker"
        for pid in "${pids[@]}"; do
            kill -s "$sig" "$pid" 2>/dev/null || true
        done
        for pid in "${pids[@]}"; do
            wait "$pid" 2>/dev/null || true
        done
        if grep -q "unbound variable" "$BATS_TEST_TMPDIR"/ocr-"$sig"-*.err 2>/dev/null; then
            fail "ocr ($sig) hit unbound variable:" "$(cat "$BATS_TEST_TMPDIR"/ocr-"$sig"-*.err)"
        fi
        while IFS= read -r p; do
            [[ -n "$p" ]] || continue
            ! pid_alive "$p" || { kill -9 "$p" 2>/dev/null || true; fail "ocr ($sig) leaked hyprpicker pid $p"; }
        done <"$picker_log"
        [[ -z "$(find "$rundir" -maxdepth 1 -name 'ocr.*.png' -o -name 'ocr-err.*' -o -name 'pick_region.*')" ]] ||
            fail "ocr ($sig) leaked temp files: $(ls -la "$rundir")"
        assert_lock_free "$rundir/slurp.lock"
    done
}

@test "concurrency: hal_swap_home and hal_restow_home keep atomic symlinks under 8-way stress and SIGTERM/SIGHUP" {
    need stow
    setup_stress_env
    local repo_a="$BATS_TEST_TMPDIR/repo_a" repo_b="$BATS_TEST_TMPDIR/repo_b"
    local r
    for r in "$repo_a" "$repo_b"; do
        mkdir -p "$r/home/.local/bin" "$r/home/.local/libexec/hal" "$r/home/.config/hypr" "$r/.git"
        cp "$REPO/.stowrc" "$r/.stowrc"
        printf '#!/usr/bin/env bash\necho %s\n' "$(basename "$r")" >"$r/home/.local/bin/hal"
        chmod +x "$r/home/.local/bin/hal"
        printf 'return { tag = "%s" }\n' "$(basename "$r")" >"$r/home/.config/hypr/hyprland.lua"
    done

    # Initial stow of repo_a.
    run env HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" bash -c '
        set -euo pipefail
        source "$1/home/.local/lib/dotfiles/hal-update.sh"
        hal_restow_home "$2"
    ' _ "$REPO" "$repo_a"
    assert_status 0

    # Concurrent readers verify hyprland.lua stays readable during 8-way restow + signals.
    local missing_flag="$BATS_TEST_TMPDIR/missing"
    (
        for _ in $(seq 1 60); do
            [[ -e "$fakehome/.config/hypr/hyprland.lua" ]] || { echo 1 >"$missing_flag"; break; }
            sleep 0.005
        done
    ) &
    local reader_pid=$!

    local -a pids=()
    local i
    for i in $(seq 0 7); do
        local tgt="$repo_a"
        ((i % 2 == 1)) && tgt="$repo_b"
        HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" bash -c '
            set -euo pipefail
            source "$1/home/.local/lib/dotfiles/hal-update.sh"
            hal_swap_home "$2"
        ' _ "$REPO" "$tgt" >"$BATS_TEST_TMPDIR/swap-$i.out" 2>"$BATS_TEST_TMPDIR/swap-$i.err" &
        pids+=("$!")
    done
    sleep 0.03
    kill -TERM "${pids[2]}" 2>/dev/null || true
    kill -HUP "${pids[5]}" 2>/dev/null || true
    for pid in "${pids[@]}"; do
        wait "$pid" 2>/dev/null || true
    done
    wait "$reader_pid" 2>/dev/null || true

    # Final swap settles cleanly to repo_b with zero dangling symlinks or temp .hal-link files.
    run env HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" bash -c '
        set -euo pipefail
        source "$1/home/.local/lib/dotfiles/hal-update.sh"
        hal_swap_home "$2"
    ' _ "$REPO" "$repo_b"
    assert_status 0
    [[ -z "$(find "$fakehome" -xtype l)" ]] || fail "dangling links left after swap stress"
    [[ -z "$(find "$fakehome" -name '.hal-link.*')" ]] || fail "temp .hal-link files leaked"
    [[ "$(readlink -f "$fakehome/.local/bin/hal")" == "$repo_b/home/.local/bin/hal" ]]
}

@test "concurrency: CommandRunner (CommandQueue) never drops rapid inputs across 8-way bursts and cancellation" {
    need node
    run node - "$REPO/home/.config/quickshell/widgets/CommandQueue.js" <<'EOF'
const fs = require("fs"), vm = require("vm"), assert = require("assert");
const src = fs.readFileSync(process.argv[2], "utf8").replace(/^\.pragma .*$/m, "");
const Q = vm.createContext({ Math, Array, Object, String, Number });
vm.runInContext(src, Q);

// 1. FIFO queue mode: 8 rapid submissions must ALL execute in exact order with zero drops.
{
    const st = Q.create("queue");
    const ran = [];
    let cur = null;
    for (let i = 0; i < 8; i++) {
        const r = Q.submit(st, { argv: ["op", String(i)], done: () => ran.push(i) });
        if (r.action === "start") cur = r.entry;
    }
    assert.strictEqual(Q.isBusy(st), true);
    let settled = 0;
    while (cur) {
        const done = Q.finish(st, cur.gen, 0);
        if (!done.stale && done.done) done.done();
        if (done.settled) settled++;
        cur = done.action === "start" ? done.entry : null;
    }
    assert.deepStrictEqual(ran, [0, 1, 2, 3, 4, 5, 6, 7], "FIFO queue dropped or reordered inputs");
    assert.strictEqual(Q.isBusy(st), false);
    assert.strictEqual(settled, 1);
}

// 2. Latest mode with per-key coalescing + "*" override + stale exit suppression.
{
    const st = Q.create("latest");
    const completed = [];
    const r0 = Q.submit(st, { argv: ["a", "0"], key: "k1", done: () => completed.push("k1:0") });
    let cur = r0.entry;
    for (let i = 1; i <= 8; i++) {
        Q.submit(st, { argv: ["a", String(i)], key: "k1", done: () => completed.push("k1:" + i) });
        Q.submit(st, { argv: ["b", String(i)], key: "k2", done: () => completed.push("k2:" + i) });
    }
    // Stale exit with wrong gen must be ignored without clearing active state.
    const staleRes = Q.finish(st, 9999, 1);
    assert.strictEqual(staleRes.stale, true);
    // Drain remaining active/pending cleanly.
    let next = staleRes.action === "start" ? staleRes.entry : null;
    while (next) {
        const res = Q.finish(st, next.gen, 0);
        if (!res.stale && res.done) res.done();
        next = res.action === "start" ? res.entry : null;
    }
    assert(completed.includes("k1:8") && completed.includes("k2:8"), "latest values were dropped: " + JSON.stringify(completed));
    assert.strictEqual(Q.isBusy(st), false);
}

// 3. Replace mode + mid-flight cancel storm (simulates SIGTERM / rapid slider scrubs).
{
    const st = Q.create("replace");
    const completed = [];
    const first = Q.submit(st, { argv: ["s", "0"], done: () => completed.push(0) });
    let lastGen = first.entry.gen;
    for (let i = 1; i <= 8; i++) {
        const res = Q.submit(st, { argv: ["s", String(i)], done: () => completed.push(i) });
        assert.strictEqual(res.action, "kill");
    }
    // Old exited run (lastGen) is stale and launches the latest replacement (8).
    const afterKill = Q.finish(st, lastGen, 143);
    assert.strictEqual(afterKill.stale, true);
    assert.strictEqual(afterKill.action, "start");
    const finalRes = Q.finish(st, afterKill.entry.gen, 0);
    assert.strictEqual(finalRes.stale, false);
    finalRes.done();
    assert.deepStrictEqual(completed, [8], "replace mode ran stale handler or dropped final value");
    assert.strictEqual(Q.isBusy(st), false);
}
EOF
    assert_status 0
}

@test "concurrency: Settings.refresh guards async bursts and never clobbers atomic Lua config writes" {
    need node
    need luac
    # 1. Verify Settings.qml routes async refreshes through guarded CommandRunner instances (never mutating live Process).
    run python3 - "$REPO/home/.config/quickshell/Settings.qml" <<'EOF'
import pathlib, re, sys
src = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"function refresh\(\): void \{(.*?)\n\t\}", src, re.S)
assert m, "Settings.refresh() not found"
body = m.group(1)
assert "if (!hyprDescribe.busy" in body, "hyprDescribe.run() must guard on .busy"
assert "if (!bedtimeGet.busy)" in body, "bedtimeGet.run() must guard on .busy"
assert re.search(r"component ApplyRunner:\s*CommandRunner", src), "ApplyRunner must extend CommandRunner"
assert re.search(r"ApplyRunner\s*\{[^}]*id:\s*uiApply", src, re.S), "uiApply must use ApplyRunner/CommandRunner"
assert re.search(r"CommandRunner\s*\{[^}]*id:\s*uiDump", src, re.S), "uiDump must use CommandRunner"
assert re.search(r"CommandRunner\s*\{[^}]*id:\s*quickAppsDump", src, re.S), "quickAppsDump must use CommandRunner"
EOF
    assert_status 0

    # 2. 8-way parallel SettingsModel Lua table generation + atomic replace stays valid Lua.
    local out_dir="$BATS_TEST_TMPDIR/settings-lua"
    mkdir -p "$out_dir"
    local -a pids=()
    local i
    for i in $(seq 0 7); do
        node - "$REPO/home/.config/quickshell/SettingsModel.js" "$out_dir" "$i" <<'EOF' &
const fs = require("fs"), vm = require("vm"), path = require("path");
const [srcPath, outDir, idx] = process.argv.slice(2);
const src = fs.readFileSync(srcPath, "utf8").replace(/^\.pragma .*$/m, "");
const ctx = vm.createContext({ Math, Date, JSON, String, Number, Array, Object, RegExp, parseFloat, isNaN, isFinite });
vm.runInContext(src, ctx);
const lua = ctx.formatTable("-- stress\n", {
    "general:layout": '"dwindle"',
    "input:sensitivity": String((-0.5 + Number(idx) * 0.1).toFixed(2)),
    "misc:vrr": String(Number(idx) % 3),
}, true);
const tmp = path.join(outDir, `.settings.lua.tmp.${process.pid}.${idx}`);
fs.writeFileSync(tmp, lua, "utf8");
fs.renameSync(tmp, path.join(outDir, "settings.lua"));
EOF
        pids+=("$!")
    done
    sleep 0.01
    kill -TERM "${pids[3]}" 2>/dev/null || true
    for pid in "${pids[@]}"; do
        wait "$pid" 2>/dev/null || true
    done
    luac -p "$out_dir/settings.lua"
}
