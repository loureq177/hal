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
assert d["notifActivationOk"] is True, d
assert d["whichKeyDefault"] is True and d["keysOpenedOverPanel"] is True and d["whichKeyReset"] is True, d
assert d["autoPauseDefaultOff"] is True and d["actionsToggleSwitchOk"] is True and d["btErrOk"] is True, d
assert d["vsyncAnimOk"] is True, d
assert d["notifOpenAnimSuppressed"] is True, d
assert d["soundOrderStable"] is True, d
assert d["launcherShellEntries"] == 0, d
assert d["notifActionsModel"] == 1 and d["notifActionsArray"] == 1, d
assert d["themeBgMain"].startswith("#") and len(d["themeBgMain"]) >= 7, d
assert d["themeTextMain"].startswith("#") and len(d["themeTextMain"]) >= 7, d
assert d["specialsCount"] > 0, d
assert d["btStatus"] == "Not connected", d
assert d["wifiStatus"] == "Sandbox", d
assert d["settingsError"] == "", d
EOF

    # 2. Exercise all 14 real HalIpc targets (read-only + error handling).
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
        "net|bluetooth|list|"
        "special|list||"
        "look|status|"
        "prefs|list||"
        "weather|status"
        "keybinds|"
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

    # Regression check (HAL-374): Focus optional goal via HalIpc (on with duration+goal, goal clear, off clears goal).
    out="$(qs_call hal mode focus on $'25\tShip HAL-374')"
    jq -e '.ok == true and .data.focus == true and .data.focusGoal == "Ship HAL-374" and .data.focusLeft > 0' >/dev/null <<<"$out" \
        || qs_fail "focus on with duration+goal failed: $out"
    out="$(qs_call hal mode focus goal "")"
    jq -e '.ok == true and .data.focus == true and .data.focusGoal == ""' >/dev/null <<<"$out" \
        || qs_fail "focus goal clear failed: $out"
    out="$(qs_call hal mode focus off "")"
    jq -e '.ok == true and .data.focus == false and .data.focusGoal == ""' >/dev/null <<<"$out" \
        || qs_fail "focus off failed: $out"

    # 2b. Exercise real `hal` Python CLI end-to-end against live HalIpc.qml (no mocks, bare noun reads).
    local cli_cmd
    for cli_cmd in "state" "panel" "volume" "microphone" "brightness" "focus" "timer" "notifications" "power" "theme" "settings" "network" "battery" "apps"; do
        IFS=' ' read -r -a cli_argv <<<"$cli_cmd"
        out="$(qs_env "$QS_TMP/.local/bin/hal" "${cli_argv[@]}" --json 2>&1)" \
            || qs_fail "hal ${cli_argv[*]} --json failed against live offscreen HalIpc: $out"
        jq -e 'type == "object" or type == "array"' >/dev/null <<<"$out" \
            || qs_fail "hal ${cli_argv[*]} --json returned non-JSON: $out"
    done

    # 2b-ii. Regression check (HAL-404 / HAL-432): `hal agents` writes hal_agents.json -> Modes ->
    # LockStatusHud live into the unified clean activity pill with privacy-safe counts only.
    local hud=""
    hud="$(qs_call test lockHudStatus)"
    jq -e '.hasActivity == false and .activityLabel == "" and .visible == false' >/dev/null <<<"$hud" \
        || qs_fail "LockStatusHud should be hidden with no agents: $hud"
    qs_env "$QS_TMP/.local/bin/hal" agents set demo-1 working "Secret build prompt" --name "PrivateAgent" --json >/dev/null
    for _ in $(seq 1 30); do
        hud="$(qs_call test lockHudStatus)"
        jq -e '.hasActivity == true and .activityLabel == "1 agent working"' >/dev/null <<<"$hud" && break
        sleep 0.05
    done
    jq -e '.hasActivity == true and .activityTone == "working" and .activityPulsing == true and .activityLabel == "1 agent working" and .visible == true' >/dev/null <<<"$hud" \
        || qs_fail "LockStatusHud did not reflect working agent live: $hud"
    qs_env "$QS_TMP/.local/bin/hal" agents set demo-2 needs-you "Approve secret prod deploy" --json >/dev/null
    for _ in $(seq 1 30); do
        hud="$(qs_call test lockHudStatus)"
        jq -e '.activityTone == "warning" and .activityLabel == "1 needs you · 1 working"' >/dev/null <<<"$hud" && break
        sleep 0.05
    done
    jq -e '.activityTone == "warning" and .activityPulsing == true and .activityLabel == "1 needs you · 1 working"' >/dev/null <<<"$hud" \
        || qs_fail "LockStatusHud did not switch to amber warning dot: $hud"
    qs_env "$QS_TMP/.local/bin/hal" agents remove demo-1 --json >/dev/null
    qs_env "$QS_TMP/.local/bin/hal" agents set demo-2 done "Finished" --json >/dev/null
    for _ in $(seq 1 30); do
        hud="$(qs_call test lockHudStatus)"
        jq -e '.activityTone == "done" and .activityLabel == "1 agent done"' >/dev/null <<<"$hud" && break
        sleep 0.05
    done
    jq -e '.activityTone == "done" and .activityPulsing == false and .activityLabel == "1 agent done"' >/dev/null <<<"$hud" \
        || qs_fail "LockStatusHud did not settle to calm done state: $hud"
    qs_env "$QS_TMP/.local/bin/hal" agents clear all --json >/dev/null
    for _ in $(seq 1 30); do
        hud="$(qs_call test lockHudStatus)"
        jq -e '.hasActivity == false and .visible == false' >/dev/null <<<"$hud" && break
        sleep 0.05
    done
    jq -e '.hasActivity == false and .activityLabel == "" and .visible == false' >/dev/null <<<"$hud" \
        || qs_fail "LockStatusHud did not hide after clearing agents: $hud"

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
assert d["lineIconTintStable"] is True, d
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
assert d["fontPickersOk"] is True, d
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
    bad="$(grep -E 'WARN scene:|ERROR scene:|ERROR qml:|TypeError:|ReferenceError:|SyntaxError:|Unable to assign|Binding loop detected|got operation finished from dropped operation|Process failed to start|DelegateModel::cancel|Cannot open:|Error decoding:' "$log" || true)"
    if [[ -n "$bad" ]]; then
        fail "Quickshell runtime/teardown logged QML errors or warnings:" "$bad"
    fi
}

@test "all 38 quickshell views pass offscreen geometry, theme, multi-scale, and keyboard oracle" {
    need qs python3 jq
    setup_qs_env
    qs_apply_env python3 "$REPO/home/.local/libexec/hal/apply-ui" --set=animation.duration=0 --no-reload >/dev/null

    # Prepare offscreen PanelWindow/PopupWindow shim and keystroke spawn probe ONLY in temp copy.
    python3 - "$QS_TMP/cfg/quickshell" "$REPO/tests/tools/qml_view_oracle.qml" <<'EOF'
import re, shutil, sys
from pathlib import Path

qs, oracle_src = Path(sys.argv[1]), Path(sys.argv[2])
shutil.copy(oracle_src, qs / "shell.qml")
(qs / "OracleProbe.qml").write_text(
    "pragma Singleton\nimport QtQuick\nQtObject { property bool recording: false; property int spawns: 0 }\n",
    encoding="utf-8",
)
cr = qs / "widgets/CommandRunner.qml"
cr_txt = cr.read_text(encoding="utf-8")
cr.write_text(
    'import ".."\n' + cr_txt.replace("function _launch(entry): void {\n", "function _launch(entry): void {\n\t\tif (OracleProbe.recording) OracleProbe.spawns++;\n", 1),
    encoding="utf-8",
)
(qs / "widgets/OffscreenPanel.qml").write_text("""pragma ComponentBehavior: Bound
import QtQuick

QtObject {
	id: panelRoot
	component EdgeBools: QtObject { property bool top: false; property bool bottom: false; property bool left: false; property bool right: false }
	component EdgeInts: QtObject { property int top: 0; property int bottom: 0; property int left: 0; property int right: 0 }
	component AnchorRect: QtObject { property int x: 0; property int y: 0; property int width: 1; property int height: 1 }
	component AnchorObj: QtObject {
		property var item: null
		property var window: null
		property int edges: 0
		property int gravity: 0
		readonly property AnchorRect rect: AnchorRect {}
	}
	property bool visible: false
	property color color: "transparent"
	property var screen: ({ name: "eDP-1", x: 0, y: 0, width: 1920, height: 1080, devicePixelRatio: 1.0 })
	property bool aboveWindows: true
	property bool focusable: false
	property int exclusiveZone: 0
	property int exclusionMode: 0
	property bool grabFocus: false
	property var mask: null
	readonly property EdgeBools panelAnchors: EdgeBools {}
	readonly property EdgeInts panelMargins: EdgeInts {}
	readonly property AnchorObj anchor: AnchorObj {}
	property int wlrLayer: 0
	property string wlrNamespace: ""
	property int wlrKeyboardFocus: 0
	property real implicitWidth: 480
	property real implicitHeight: 640
	property real width: Math.max(1, Math.round(implicitWidth))
	property real height: Math.max(1, Math.round(implicitHeight))
	readonly property Item contentItem: Item {
		id: body
		width: panelRoot.width
		height: panelRoot.height
	}
	default property alias data: body.data
}
""", encoding="utf-8")

for qml in qs.rglob("*.qml"):
    if qml.name in ("OffscreenPanel.qml", "OracleProbe.qml", "shell.qml"):
        continue
    txt = qml.read_text(encoding="utf-8")
    changed = False
    if re.search(r"\b(PanelWindow|PopupWindow)\s*\{", txt):
        depth = len(qml.relative_to(qs).parts) - 1
        if "widgets" not in txt and qml.parent.name != "widgets":
            wimp = '"widgets"' if depth == 0 else ('"../widgets"' if depth == 1 else '"../../widgets"')
            txt = re.sub(r"^(import\s+)", f"import {wimp}\n\\1", txt, count=1, flags=re.M)
        txt = re.sub(r"\b(PanelWindow|PopupWindow)\s*\{", "OffscreenPanel {", txt)
        changed = True
    if "WlrLayershell." in txt:
        txt = txt.replace("WlrLayershell.layer:", "wlrLayer:").replace("WlrLayershell.namespace:", "wlrNamespace:").replace("WlrLayershell.keyboardFocus:", "wlrKeyboardFocus:")
        changed = True
    new_txt = re.sub(r"(?m)^(\t+)anchors\s*\{([^}]*)\}", lambda m: (m.group(1) + "panelAnchors {" + m.group(2) + "}") if not re.search(r"\b(parent|fill|centerIn|horizontalCenter|verticalCenter)\b", m.group(2)) else m.group(0), txt)
    new_txt = re.sub(r"(?m)^(\t+)anchors\.(top|bottom|left|right)\s*:\s*([^\n]+)", lambda m: (m.group(1) + f"panelAnchors.{m.group(2)}: {m.group(3)}") if not re.search(r"\b(parent|\w+\.(top|bottom|left|right|horizontalCenter|verticalCenter))\b", m.group(3)) else m.group(0), new_txt)
    new_txt = re.sub(r"(?m)^(\t+)margins\s*\{", r"\1panelMargins {", new_txt)
    new_txt = re.sub(r"(?m)^(\t+)margins\.(top|bottom|left|right)\s*:", r"\1panelMargins.\2:", new_txt)
    if new_txt != txt:
        txt, changed = new_txt, True
    if changed:
        qml.write_text(txt, encoding="utf-8")
EOF

    local log="$QS_TMP/qs-oracle.log"
    qs_pid=""
    qs_env --exec QT_QPA_PLATFORM=offscreen qs -p "$QS_TMP/cfg/quickshell/shell.qml" >"$log" 2>&1 3>&- &
    qs_pid=$!

    local res=""
    for _ in $(seq 1 50); do
        kill -0 "$qs_pid" 2>/dev/null || qs_fail "view oracle quickshell exited before IPC ready"
        if res="$(qs_call viewOracle runBatch empty 0 1.0 2>/dev/null)" && [[ "$res" == "{"* ]]; then
            break
        fi
        res=""
        sleep 0.1
    done
    [[ -n "$res" ]] || qs_fail "timed out waiting for view oracle IPC"

    # Fixture 1 (empty), Fixture 2 (60-char Unicode/PL stress), Fixture 3 (2 monitors + scales 1.0/1.25/1.5)
    local -a runs=(
        "empty|0|1.0"
        "stress|0|1.0"
        "stress|1|1.25"
        "stress|1|1.5"
    )
    local r spec fx mi sc dark_bg=""
    for spec in "${runs[@]}"; do
        IFS='|' read -r fx mi sc <<<"$spec"
        if [[ "$spec" == "empty|0|1.0" ]]; then
            r="$res"
        else
            r="$(qs_call viewOracle runBatch "$fx" "$mi" "$sc")" || qs_fail "viewOracle runBatch failed for $spec"
        fi
        python3 - "$spec" "$r" <<'EOF' || qs_fail "view oracle failed on $spec"
import json, sys
spec, data = sys.argv[1], json.loads(sys.argv[2])
assert data["views"] == 38, f"{spec}: expected 38 views, got {data['views']}"
assert not data["errors"], f"{spec}: {len(data['errors'])} error(s):\n" + "\n".join(data["errors"])
EOF
        [[ -n "$dark_bg" ]] || dark_bg="$(jq -r '.themeBg' <<<"$r")"
    done

    # Fixture 4: light theme live reload + full 38-view pass
    qs_apply_env python3 "$REPO/home/.local/libexec/hal/apply-ui" \
        --set=colors.bg_main=#eff1f5 --set=colors.bg_card=#ffffff --set=colors.text_main=#4c4f69 --no-reload >/dev/null
    local light_res=""
    for _ in $(seq 1 30); do
        light_res="$(qs_call viewOracle runBatch stress 0 1.25)" || qs_fail "viewOracle light run failed"
        [[ "$(jq -r '.themeBg' <<<"$light_res")" != "$dark_bg" ]] && break
        sleep 0.1
    done
    python3 - "$dark_bg" "$light_res" <<'EOF' || qs_fail "view oracle light-theme fixture failed"
import json, sys
dark_bg, data = sys.argv[1], json.loads(sys.argv[2])
assert data["themeBg"] != dark_bg, f"Theme did not switch to light (still {dark_bg})"
assert data["views"] == 38 and not data["errors"], f"light errors: {data['errors']}"
EOF

    cleanup_qs

    local bad
    bad="$(grep -E 'WARN scene:|ERROR scene:|ERROR qml:|TypeError:|ReferenceError:|SyntaxError:|Unable to assign|Binding loop detected|got operation finished from dropped operation|Process failed to start|DelegateModel::cancel|Cannot open:' "$log" || true)"
    if [[ -n "$bad" ]]; then
        fail "38-view oracle logged runtime/teardown warnings:" "$bad"
    fi
}
