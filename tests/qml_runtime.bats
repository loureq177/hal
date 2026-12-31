#!/usr/bin/env bats
# Offscreen Quickshell runtime integration tests: boots all 14 singletons, HalIpc,
# and core widgets under QT_QPA_PLATFORM=offscreen (no Wayland compositor needed)
# against real libexec/hal tools and asserts zero runtime or teardown warnings.

load helpers

qs_apply_env() {
    env -u XDG_DATA_HOME \
        HOME="$QS_TMP" \
        XDG_CONFIG_HOME="$QS_TMP/cfg" \
        XDG_CACHE_HOME="$QS_TMP/cache" \
        XDG_STATE_HOME="$QS_TMP/state" \
        "$@"
}

qs_env() {
    local -a prefix=()
    if [[ "${1:-}" == "--exec" ]]; then
        prefix=(exec)
        shift
    fi
    "${prefix[@]}" env -u WAYLAND_DISPLAY -u DISPLAY -u HYPRLAND_INSTANCE_SIGNATURE -u DBUS_SESSION_BUS_ADDRESS \
        HOME="$QS_TMP" \
        XDG_RUNTIME_DIR="$QS_TMP/run" \
        XDG_CONFIG_HOME="$QS_TMP/cfg" \
        XDG_CACHE_HOME="$QS_TMP/cache" \
        XDG_STATE_HOME="$QS_TMP/state" \
        PATH="$QS_TMP/.local/bin:$PATH" \
        HAL_SANDBOX=1 \
        "$@"
}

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
    cp -R "$REPO/home/.config/quickshell" "$QS_TMP/cfg/quickshell"
    cp -R "$REPO/home/.config/ui" "$QS_TMP/cfg/ui"
    cp -R "$REPO/home/.config/apps" "$QS_TMP/cfg/apps"
    cp -R "$REPO/home/.config/hypr" "$QS_TMP/cfg/hypr"
    cp "$REPO/tests/tools/qml_runtime_test.qml" "$QS_TMP/cfg/quickshell/shell.qml"
    ln -s "$REPO/home/.local/bin/hal" "$QS_TMP/.local/bin/hal"
    ln -s "$REPO/home/.local/libexec/hal" "$QS_TMP/.local/libexec/hal"
    ln -s "$REPO/home/.local/lib/hal" "$QS_TMP/.local/lib/hal"
    ln -s "$REPO/home/.local/lib/dotfiles" "$QS_TMP/.local/lib/dotfiles"
    printf '{"barPosition":"top"}\n' >"$QS_TMP/cfg/quickshell/prefs.json"
    # Regression guard (HAL-292): stale persistent focus.json must not re-enable Focus mode after reboot.
    mkdir -p "$QS_TMP/state/quickshell"
    printf '{"dnd":true,"from":1,"until":0}\n' >"$QS_TMP/state/quickshell/focus.json"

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
    qs_apply_env python3 "$REPO/home/.local/libexec/hal/apply-apps" --no-reload >/dev/null
}

qs_call() {
    qs_env qs ipc call "$@"
}

cleanup_qs() {
    [[ -n "${qs_pid:-}" ]] || return 0
    if kill -0 "$qs_pid" 2>/dev/null; then
        kill -TERM "$qs_pid" 2>/dev/null || true
        for _ in $(seq 1 30); do
            kill -0 "$qs_pid" 2>/dev/null || break
            sleep 0.1
        done
        kill -KILL "$qs_pid" 2>/dev/null || true
    fi
    wait "$qs_pid" 2>/dev/null || true
    qs_pid=""
}

teardown() {
    cleanup_qs
}

qs_fail() {
    cleanup_qs
    [[ -f "${log:-}" ]] && cat "$log" >&2
    fail "$@"
}

@test "quickshell singletons, HalIpc, widgets, real apply-ui/apps, and teardown run with zero QML errors" {
    need qs python3 jq
    setup_qs_env

    local log="$QS_TMP/qs.log"
    qs_pid=""
    qs_env --exec QT_QPA_PLATFORM=offscreen qs -p "$QS_TMP/cfg/quickshell/shell.qml" >"$log" 2>&1 3>&- &
    qs_pid=$!

    # Wait for IPC readiness.
    local probe=""
    for _ in $(seq 1 50); do
        kill -0 "$qs_pid" 2>/dev/null || qs_fail "quickshell exited before IPC became ready"
        if probe="$(qs_call test probe 2>/dev/null)" && [[ "$probe" == "{"* ]]; then
            break
        fi
        probe=""
        sleep 0.1
    done
    [[ -n "$probe" ]] || qs_fail "timed out waiting for offscreen quickshell IPC"

    # 1. Verify all 14 singletons and core widgets booted cleanly.
    python3 - "$probe" <<'EOF' || qs_fail "offscreen quickshell probe assertion failed"
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True, d
assert d["singletonCount"] == 14, d
assert d["widgetCount"] >= 13, d
assert d["specialFsOn"] is True and d["specialFsHidden"] is False and d["specialOverRegularFs"] is True, d
assert d["nightSlotSameAcrossMidnight"] is True, d
assert d["accelHasEmpty"] is False, d
assert len(d["pillLabelWidths"]) == 2 and all(w > 10 for w in d["pillLabelWidths"]), d
assert d["wheelScrollStacked"] is True, d
assert d["focusSummaryOk"] is True and d["focusSummaryDismissOk"] is True, d
assert d["criticalKept"] is True, d
assert d["dismissNoToastKeptHistory"] is True and d["dismissPanelOpenKeptToast"] is True and d["dismissVisibleToastRemoved"] is True, d
assert d["screensaverDisabledOk"] is True, d
assert d["focusedNativeSuppressed"] is True and d["focusedBrowserAllowed"] is True, d
assert d["whichKeyDefault"] is True and d["keysOpenedOverPanel"] is True and d["whichKeyReset"] is True, d
assert d["autoPauseDefaultOff"] is True and d["actionsToggleSwitchOk"] is True, d
assert d["launcherShellEntries"] == 0, d
assert d["notifActionsModel"] == 1 and d["notifActionsArray"] == 1, d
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
        "now|status||"
        "apps|list|"
    )
    local out call
    for call in "${ipc_checks[@]}"; do
        IFS='|' read -r -a argv <<<"$call"
        # Bash strips a trailing empty field after the final delimiter.
        [[ "$call" == *"|" ]] && argv+=("")
        out="$(qs_call hal "${argv[@]}")" || qs_fail "HalIpc call failed: ${argv[*]}"
        jq -e '.ok == true' >/dev/null <<<"$out" || qs_fail "HalIpc returned non-ok for '${argv[*]}': $out"
    done

    # Invalid action must fail gracefully with ok=false, never throw/crash.
    out="$(qs_call hal panel bogus-action "" "")"
    jq -e '.ok == false' >/dev/null <<<"$out" || qs_fail "expected ok=false for invalid panel action, got: $out"

    # Regression check (HAL-286): numeric string prefs (e.g. ZIP code) stay strings; kelvin enforces 2500..5500.
    out="$(qs_call hal prefs set weatherCity 10001)"
    jq -e '.ok == true and .data.value == "10001"' >/dev/null <<<"$out" || qs_fail "prefs set numeric string failed: $out"
    qs_call hal prefs reset weatherCity "" >/dev/null
    # Regression check (HAL-339): recordCamDevice preference defaults to "auto" and persists /dev/video* selection.
    out="$(qs_call hal prefs get recordCamDevice "")"
    jq -e '.ok == true and .data.value == "auto"' >/dev/null <<<"$out" || qs_fail "recordCamDevice default check failed: $out"
    out="$(qs_call hal prefs set recordCamDevice /dev/video10)"
    jq -e '.ok == true and .data.value == "/dev/video10"' >/dev/null <<<"$out" || qs_fail "recordCamDevice set failed: $out"
    qs_call hal prefs reset recordCamDevice "" >/dev/null
    out="$(qs_call hal mode nightlight kelvin 6500)"
    jq -e '.ok == false' >/dev/null <<<"$out" || qs_fail "expected ok=false for out-of-range kelvin 6500: $out"

    # 2b. Exercise real `hal` Python CLI end-to-end against live HalIpc.qml (no mocks).
    local cli_cmd
    for cli_cmd in "state" "panel status" "mode" "now status" "notifications list" "power status" "look status" "prefs list"; do
        IFS=' ' read -r -a cli_argv <<<"$cli_cmd"
        out="$(qs_env "$QS_TMP/.local/bin/hal" "${cli_argv[@]}" --json 2>&1)" \
            || qs_fail "hal ${cli_argv[*]} --json failed against live offscreen HalIpc: $out"
        jq -e 'type == "object" or type == "array"' >/dev/null <<<"$out" \
            || qs_fail "hal ${cli_argv[*]} --json returned non-JSON: $out"
    done

    # 2c. Regression check (HAL-285): CommandRunner handles re-entrant run() inside done without premature settled.
    qs_call test testReentrantRunner >/dev/null
    local rr=""
    for _ in $(seq 1 30); do
        rr="$(qs_call test reentrantRunnerStatus)"
        if jq -e '.runs == 2 and .busy == false' >/dev/null <<<"$rr"; then
            break
        fi
        sleep 0.1
    done
    jq -e '.runs == 2 and .settledCount == 1 and .busy == false' >/dev/null <<<"$rr" \
        || qs_fail "CommandRunner re-entrant run failed: $rr"

    # 2d. Behavioral Qt6 input checks (wheel routing, PillBar click, SelectList key nav).
    local behav=""
    behav="$(qs_call test runBehavioral)" || qs_fail "runBehavioral IPC failed"
    python3 - "$behav" <<'EOF' || qs_fail "behavioral UI assertions failed: $behav"
import json, sys
d = json.loads(sys.argv[1])
assert d["sliderHits"] == 1 and d["sliderStoleScroll"] is False, d
assert d["rowInnerHits"] == 1 and d["rowHitWheelScroll"] is True, d
assert d["pickedKey"] == "b", d
assert d["idxDown"] == 1 and d["idxK"] == 0 and d["activatedIndex"] == 1, d
assert d["devRowFits"] is True and d["devLongTruncated"] is True and d["devShortNotTruncated"] is True, d
EOF
    local scrolled=""
    for _ in $(seq 1 20); do
        scrolled="$(qs_call test wheelScrollPosition)"
        if jq -e '.contentY > 20' >/dev/null <<<"$scrolled"; then
            break
        fi
        sleep 0.05
    done
    jq -e '.contentY > 20' >/dev/null <<<"$scrolled" \
        || qs_fail "WheelScroll did not scroll Flickable on normal-row wheel event: $scrolled"

    # 3. Trigger Settings.refresh() against real apply-ui --dump & apply-apps --dump.
    qs_call test refreshSettings >/dev/null
    local st=""
    for _ in $(seq 1 40); do
        st="$(qs_call test settingsStatus)"
        if jq -e '.uiChoicesKeys > 0 and .uiValuesKeys > 0 and .quickRowCount > 0' >/dev/null <<<"$st"; then
            break
        fi
        sleep 0.1
    done
    python3 - "$st" <<'EOF' || qs_fail "Settings.refresh assertions failed"
import json, sys
d = json.loads(sys.argv[1])
assert d["uiChoicesKeys"] > 0, f"Settings.refresh did not populate uiChoices: {d}"
assert d["uiValuesKeys"] > 0, f"Settings.refresh did not populate uiValues: {d}"
assert d["lastError"] == "", f"Settings.refresh recorded lastError: {d}"
assert d["appsPageLabel"] == "Default Apps", d
assert d["quickAppsPageLabel"] == "Quick Apps", d
assert d["quickRowCount"] > 0 and d["quickRowHintsOk"] is True, d
assert d["prunedOk"] is True, d
assert d["multiTabsVisible"] is True and d["cycledToDp1"] is True and d["singleTabsHidden"] is True, d
assert d["sliderInlineOk"] is True, d
assert d["browseNavOk"] is True, d
EOF

    # 4. Run real apply-ui theme switch and verify Theme.qml updates live without warnings.
    # Also assert stale stateDir/quickshell/focus.json did not auto-enable Focus mode (HAL-292).
    local focus_st
    focus_st="$(qs_call hal mode focus status "")"
    jq -e '.ok == true and .data.focus == false' >/dev/null <<<"$focus_st" \
        || qs_fail "Modes.qml restored Focus mode from persistent stateDir instead of session runDir: $focus_st"

    local before_bg
    before_bg="$(jq -r '.themeBgMain' <<<"$st")"
    qs_apply_env python3 "$REPO/home/.local/libexec/hal/apply-ui" --set=theme.name=dracula --no-reload >/dev/null
    local after_bg="$before_bg"
    for _ in $(seq 1 30); do
        after_bg="$(qs_call test settingsStatus | jq -r '.themeBgMain')"
        [[ "$after_bg" != "$before_bg" ]] && break
        sleep 0.1
    done
    [[ "$after_bg" != "$before_bg" ]] \
        || qs_fail "Theme.qml did not reload ui.json after apply-ui --set=theme.name=dracula (still $before_bg)"

    # 5. Clean SIGTERM teardown and check the ENTIRE runtime + teardown log for QML/runtime bugs.
    cleanup_qs

    local bad
    bad="$(grep -E 'WARN scene:|ERROR scene:|ERROR qml:|TypeError:|ReferenceError:|SyntaxError:|Unable to assign|Binding loop detected|got operation finished from dropped operation|Process failed to start|DelegateModel::cancel|Cannot open:' "$log" || true)"
    if [[ -n "$bad" ]]; then
        fail "Quickshell runtime/teardown logged QML errors or warnings:" "$bad"
    fi
}
