#!/usr/bin/env bats
# Offscreen Quickshell runtime integration tests: boots all 14 singletons, HalIpc,
# and core widgets under QT_QPA_PLATFORM=offscreen (no Wayland compositor needed)
# against real libexec/hal tools and asserts zero runtime or teardown warnings.

load helpers

setup_qs_env() {
    QS_TMP="$BATS_TEST_TMPDIR/qs-runtime"
    mkdir -p \
        "$QS_TMP/run" \
        "$QS_TMP/cfg" \
        "$QS_TMP/cache" \
        "$QS_TMP/state" \
        "$QS_TMP/.local/bin" \
        "$QS_TMP/.local/libexec" \
        "$QS_TMP/.local/lib"
    cp -r "$REPO/home/.config/quickshell" "$QS_TMP/cfg/quickshell"
    cp -r "$REPO/home/.config/ui" "$QS_TMP/cfg/ui"
    cp -r "$REPO/home/.config/apps" "$QS_TMP/cfg/apps"
    cp -r "$REPO/home/.config/hypr" "$QS_TMP/cfg/hypr"
    cp "$REPO/tests/tools/qml_runtime_test.qml" "$QS_TMP/cfg/quickshell/shell.qml"
    ln -s "$REPO/home/.local/bin/hal" "$QS_TMP/.local/bin/hal"
    ln -s "$REPO/home/.local/libexec/hal" "$QS_TMP/.local/libexec/hal"
    ln -s "$REPO/home/.local/lib/hal" "$QS_TMP/.local/lib/hal"
    ln -s "$REPO/home/.local/lib/dotfiles" "$QS_TMP/.local/lib/dotfiles"
    printf '{"barPosition":"top"}\n' >"$QS_TMP/cfg/quickshell/prefs.json"

    # Minimal CI containers omit hardware-only system tools (brightnessctl, nmcli, etc.).
    # Provide empty-exit shims only when absent so `Process failed to start` stays strict
    # for all internal hal binaries and libexec scripts.
    local ext_tool
    for ext_tool in brightnessctl nmcli powerprofilesctl playerctl pactl wpctl; do
        if ! command -v "$ext_tool" >/dev/null 2>&1; then
            printf '#!/usr/bin/env sh\nexit 1\n' >"$QS_TMP/.local/bin/$ext_tool"
            chmod +x "$QS_TMP/.local/bin/$ext_tool"
        fi
    done

    # Render real apps.json / apps.lua from catalog.toml so Prefs & Commands load real outputs.
    env -u XDG_DATA_HOME \
        HOME="$QS_TMP" \
        XDG_CONFIG_HOME="$QS_TMP/cfg" \
        XDG_CACHE_HOME="$QS_TMP/cache" \
        XDG_STATE_HOME="$QS_TMP/state" \
        python3 "$REPO/home/.local/libexec/hal/apply-apps" --no-reload >/dev/null
}

qs_call() {
    env -u WAYLAND_DISPLAY -u DISPLAY -u HYPRLAND_INSTANCE_SIGNATURE -u DBUS_SESSION_BUS_ADDRESS \
        HOME="$QS_TMP" \
        XDG_RUNTIME_DIR="$QS_TMP/run" \
        XDG_CONFIG_HOME="$QS_TMP/cfg" \
        XDG_CACHE_HOME="$QS_TMP/cache" \
        XDG_STATE_HOME="$QS_TMP/state" \
        PATH="$QS_TMP/.local/bin:$PATH" \
        HAL_SANDBOX=1 \
        qs ipc call "$@"
}

@test "quickshell singletons, HalIpc, widgets, real apply-ui/apps, and teardown run with zero QML errors" {
    need qs python3 jq
    setup_qs_env

    local log="$QS_TMP/qs.log"
    env -u WAYLAND_DISPLAY -u DISPLAY -u HYPRLAND_INSTANCE_SIGNATURE -u DBUS_SESSION_BUS_ADDRESS \
        HOME="$QS_TMP" \
        XDG_RUNTIME_DIR="$QS_TMP/run" \
        XDG_CONFIG_HOME="$QS_TMP/cfg" \
        XDG_CACHE_HOME="$QS_TMP/cache" \
        XDG_STATE_HOME="$QS_TMP/state" \
        PATH="$QS_TMP/.local/bin:$PATH" \
        HAL_SANDBOX=1 \
        QT_QPA_PLATFORM=offscreen \
        qs -p "$QS_TMP/cfg/quickshell/shell.qml" >"$log" 2>&1 &
    local qs_pid=$!

    cleanup_qs() {
        if kill -0 "$qs_pid" 2>/dev/null; then
            kill -TERM "$qs_pid" 2>/dev/null || true
            for _ in $(seq 1 30); do
                kill -0 "$qs_pid" 2>/dev/null || break
                sleep 0.1
            done
            kill -KILL "$qs_pid" 2>/dev/null || true
        fi
        wait "$qs_pid" 2>/dev/null || true
    }

    # Wait for IPC readiness.
    local probe=""
    for _ in $(seq 1 50); do
        if ! kill -0 "$qs_pid" 2>/dev/null; then
            cat "$log" >&2
            fail "quickshell exited before IPC became ready"
        fi
        if probe="$(qs_call test probe 2>/dev/null)" && [[ "$probe" == "{"* ]]; then
            break
        fi
        probe=""
        sleep 0.1
    done
    if [[ -z "$probe" ]]; then
        cleanup_qs
        cat "$log" >&2
        fail "timed out waiting for offscreen quickshell IPC"
    fi

    # 1. Verify all 14 singletons and core widgets booted cleanly.
    python3 - "$probe" <<'EOF' || { cleanup_qs; cat "$log" >&2; return 1; }
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True, d
assert d["singletonCount"] == 14, d
assert d["widgetCount"] >= 15, d
assert d["themeBgMain"].startswith("#") and len(d["themeBgMain"]) >= 7, d
assert d["themeTextMain"].startswith("#") and len(d["themeTextMain"]) >= 7, d
assert d["specialsCount"] > 0, d
assert d["btStatus"] == "Not connected", d
assert d["wifiStatus"] == "Sandbox", d
assert d["settingsError"] == "", d
EOF

    # 2. Exercise all 15 real HalIpc targets (read-only + error handling).
    local -a ipc_checks=(
        "state"
        "panel|status||"
        "power|status||"
        "mode|focus|status|"
        "mode|nightlight|status|"
        "mode|record|status|"
        "audio|status||"
        "brightness|status|"
        "notifications|list||"
        "net|wifi|list|"
        "net|bt|list|"
        "special|list||"
        "look|status|"
        "prefs|list||"
        "weather|status"
        "keybinds|"
        "commands|list|"
        "apps|list|"
    )
    local out call
    for call in "${ipc_checks[@]}"; do
        IFS='|' read -r -a argv <<<"$call"
        # Bash strips a trailing empty field after the final delimiter.
        [[ "$call" == *"|" ]] && argv+=("")
        if ! out="$(qs_call hal "${argv[@]}")"; then
            cleanup_qs
            cat "$log" >&2
            fail "HalIpc call failed: ${argv[*]}"
        fi
        if ! jq -e '.ok == true' >/dev/null <<<"$out"; then
            cleanup_qs
            cat "$log" >&2
            fail "HalIpc returned non-ok for '${argv[*]}': $out"
        fi
    done

    # Invalid action must fail gracefully with ok=false, never throw/crash.
    out="$(qs_call hal panel bogus-action "" "")"
    jq -e '.ok == false' >/dev/null <<<"$out" || {
        cleanup_qs
        fail "expected ok=false for invalid panel action, got: $out"
    }

    # 2b. Exercise real `hal` Python CLI end-to-end against live HalIpc.qml (no mocks).
    local cli_cmd
    for cli_cmd in "state" "panel status" "mode" "notifications list" "power status" "look status" "prefs list"; do
        IFS=' ' read -r -a cli_argv <<<"$cli_cmd"
        if ! out="$(env -u WAYLAND_DISPLAY -u DISPLAY -u HYPRLAND_INSTANCE_SIGNATURE -u DBUS_SESSION_BUS_ADDRESS \
            HOME="$QS_TMP" XDG_RUNTIME_DIR="$QS_TMP/run" XDG_CONFIG_HOME="$QS_TMP/cfg" \
            XDG_CACHE_HOME="$QS_TMP/cache" XDG_STATE_HOME="$QS_TMP/state" \
            PATH="$QS_TMP/.local/bin:$PATH" HAL_SANDBOX=1 \
            "$QS_TMP/.local/bin/hal" "${cli_argv[@]}" --json 2>&1)"; then
            cleanup_qs
            cat "$log" >&2
            fail "hal ${cli_argv[*]} --json failed against live offscreen HalIpc: $out"
        fi
        if ! jq -e 'type == "object" or type == "array"' >/dev/null <<<"$out"; then
            cleanup_qs
            cat "$log" >&2
            fail "hal ${cli_argv[*]} --json returned non-JSON: $out"
        fi
    done

    # 3. Trigger Settings.refresh() against real apply-ui --dump & apply-apps --dump.
    qs_call test refreshSettings >/dev/null
    local st=""
    for _ in $(seq 1 40); do
        st="$(qs_call test settingsStatus)"
        if jq -e '.uiChoicesKeys > 0 and .uiValuesKeys > 0' >/dev/null <<<"$st"; then
            break
        fi
        sleep 0.1
    done
    python3 - "$st" <<'EOF' || { cleanup_qs; cat "$log" >&2; return 1; }
import json, sys
d = json.loads(sys.argv[1])
assert d["uiChoicesKeys"] > 0, f"Settings.refresh did not populate uiChoices: {d}"
assert d["uiValuesKeys"] > 0, f"Settings.refresh did not populate uiValues: {d}"
assert d["lastError"] == "", f"Settings.refresh recorded lastError: {d}"
EOF

    # 4. Run real apply-ui theme switch and verify Theme.qml updates live without warnings.
    local before_bg
    before_bg="$(jq -r '.themeBgMain' <<<"$st")"
    env -u XDG_DATA_HOME \
        HOME="$QS_TMP" \
        XDG_CONFIG_HOME="$QS_TMP/cfg" \
        XDG_CACHE_HOME="$QS_TMP/cache" \
        XDG_STATE_HOME="$QS_TMP/state" \
        python3 "$REPO/home/.local/libexec/hal/apply-ui" --set=theme.name=dracula --no-reload >/dev/null
    local after_bg="$before_bg"
    for _ in $(seq 1 30); do
        after_bg="$(qs_call test settingsStatus | jq -r '.themeBgMain')"
        [[ "$after_bg" != "$before_bg" ]] && break
        sleep 0.1
    done
    if [[ "$after_bg" == "$before_bg" ]]; then
        cleanup_qs
        cat "$log" >&2
        fail "Theme.qml did not reload ui.json after apply-ui --set=theme.name=dracula (still $before_bg)"
    fi

    # 5. Clean SIGTERM teardown and check the ENTIRE runtime + teardown log for QML/runtime bugs.
    cleanup_qs

    local bad
    bad="$(grep -E 'WARN scene:|ERROR scene:|ERROR qml:|TypeError:|ReferenceError:|SyntaxError:|Unable to assign|Binding loop detected|got operation finished from dropped operation|Process failed to start|DelegateModel::cancel|Cannot open:' "$log" || true)"
    if [[ -n "$bad" ]]; then
        fail "Quickshell runtime/teardown logged QML errors or warnings:" "$bad"
    fi
}
