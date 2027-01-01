#!/usr/bin/env bats
# Regression tests for tests/pr-guard (prod LOC limit, baseline ratchet, test deletion holdout).

load helpers

_init_guard_repo() {
    local r="$1"
    mkdir -p "$r/tests" "$r/home/.local/bin"
    git -C "$r" init -q -b main
    git -C "$r" config user.email test@example.com
    git -C "$r" config user.name test
    printf '{"max_pr_prod_loc": 20, "dp2_anim_p95_max_ms": 18}\n' >"$r/tests/baselines.json"
    printf '%s\n' '@test "keep me" {' '    true' '}' >"$r/tests/sample.bats"
    printf '#!/usr/bin/env sh\necho ok\n' >"$r/home/.local/bin/demo"
    git -C "$r" add -A && git -C "$r" commit -q -m "chore: init"
    git -C "$r" checkout -q -b feat/test
}

@test "pr-guard passes small diffs and blocks >limit prod LOC, loosened baselines, and deleted tests" {
    local r="$BATS_TEST_TMPDIR/repo"
    _init_guard_repo "$r"

    printf 'echo ok2\n' >>"$r/home/.local/bin/demo"
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    assert_status 0

    seq 1 25 | sed 's/^/echo /' >>"$r/home/.local/bin/demo"
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"limit 20"* ]]
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree --labels allow-large-pr
    assert_status 0
    git -C "$r" checkout -- home/.local/bin/demo

    printf '{"max_pr_prod_loc": 20, "dp2_anim_p95_max_ms": 15}\n' >"$r/tests/baselines.json"
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    assert_status 0

    printf '{"max_pr_prod_loc": 20, "dp2_anim_p95_max_ms": 25}\n' >"$r/tests/baselines.json"
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"dp2_anim_p95_max_ms"* ]]
    # Loosening baselines has no label bypass.
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree --labels allow-baseline-change,allow-test-removal,allow-large-pr
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"dp2_anim_p95_max_ms"* ]]
    git -C "$r" checkout -- tests/baselines.json

    rm "$r/tests/sample.bats"
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"removed 1 test case"* ]]
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree --labels allow-test-removal
    assert_status 0
}

@test "pr-guard requires a regression test on fix/* branches" {
    local r="$BATS_TEST_TMPDIR/fix-repo"
    _init_guard_repo "$r"
    git -C "$r" checkout -q -b fix/sample-bug

    printf 'echo fixed\n' >>"$r/home/.local/bin/demo"
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"without adding or updating a regression test"* ]]

    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree --labels allow-no-test
    assert_status 0

    printf '%s\n' '@test "regression" {' '    true' '}' >>"$r/tests/sample.bats"
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    assert_status 0
}

@test "qml_check catches missing WhichKey activeSource property on Drawer base (HAL-371 class)" {
    local copy="$BATS_TEST_TMPDIR/hal-copy"
    mkdir -p "$copy/home/.config"
    cp -R "$REPO/home/.config/quickshell" "$copy/home/.config/quickshell"
    sed -i '/property int hintBottomOffset/d' "$copy/home/.config/quickshell/widgets/Drawer.qml"
    run python3 "$REPO/tests/tools/qml_check.py" hygiene "$copy" home/.config/quickshell/widgets/Drawer.qml
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"lacks property 'hintBottomOffset'"* ]]
}

@test "qml_check catches unguarded parent anchor in Repeater root delegate" {
    local copy="$BATS_TEST_TMPDIR/hal-repeater"
    mkdir -p "$copy/home/.config/quickshell/views"
    cat >"$copy/home/.config/quickshell/views/Bad.qml" <<'QML'
import QtQuick
Row {
    Repeater {
        model: 2
        delegate: Rectangle {
            anchors.verticalCenter: parent.verticalCenter
        }
    }
}
QML
    run python3 "$REPO/tests/tools/qml_check.py" hygiene "$copy" home/.config/quickshell/views/Bad.qml
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"Repeater delegate anchors directly to parent.* without null guard"* ]]
}

@test "pr-guard enforces total prod LOC, >400 LOC god-file, and CLI command ceilings" {
    local r="$BATS_TEST_TMPDIR/ceilings-repo"
    _init_guard_repo "$r"
    git -C "$r" checkout -q main
    mkdir -p "$r/home/.local/lib/hal"
    cat >"$r/home/.local/lib/hal/help.py" <<'PY'
COMMANDS = (
    CmdSpec("state", (), "hal state", "State"),
    CmdSpec("health", (), "hal health", "Health"),
)
LIBEXEC_PASSTHROUGH = {"update": ("sysupdate", "Update", [])}
MODE_SHORTHANDS = {"focus"}
LOOK_SHORTHANDS = set()
PY
    printf '{"max_pr_prod_loc": 500, "max_prod_loc": 20, "max_files_over_400_loc": 0, "max_cli_top_level_commands": 4}\n' >"$r/tests/baselines.json"
    git -C "$r" add -A && git -C "$r" commit -q -m "chore: ceilings baseline"
    git -C "$r" checkout -q -b feat/ceilings

    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    assert_status 0

    # Adding a 5th CLI command breaks the CLI ceiling.
    sed -i 's/"focus"/"focus", "timer"/' "$r/home/.local/lib/hal/help.py"
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"5 top-level commands (ceiling 4)"* ]]
    git -C "$r" checkout -- home/.local/lib/hal/help.py

    # Exceeding total prod LOC and creating a >400 LOC file both fail with no label bypass.
    seq 1 405 | sed 's/^/# /' >"$r/home/.local/bin/giant.sh"
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"Total prod code is"* ]]
    [[ "$output" == *"exceed 400 LOC (ceiling 0)"* ]]
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree --labels allow-baseline-change,allow-test-removal,allow-large-pr
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"Total prod code is"* ]]
    [[ "$output" == *"exceed 400 LOC (ceiling 0)"* ]]
}

@test "tests/gate skips sandbox smoke by default, runs it with --live, and honors hal-tested-tree stamp" {
    local r="$BATS_TEST_TMPDIR/gate-repo"
    mkdir -p "$r/tests" "$r/home/.local/bin" "$r/home/.config/quickshell"
    cp "$REPO/tests/gate" "$r/tests/gate"
    cp "$REPO/tests/pr-guard" "$r/tests/pr-guard"
    chmod +x "$r/tests/gate" "$r/tests/pr-guard"
    printf '{"max_pr_prod_loc": 250}\n' >"$r/tests/baselines.json"
    cat >"$r/tests/run" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == "--changed" ]] && exit 0
echo "full-run" >>"$BATS_TEST_TMPDIR/gate.log"
git_dir="$(git -C "$(dirname "$0")/.." rev-parse --absolute-git-dir)"
tmp_idx="$(mktemp)"
trap 'rm -f "${tmp_idx:-}"' EXIT
cp "$git_dir/index" "$tmp_idx"
GIT_INDEX_FILE="$tmp_idx" git -C "$(dirname "$0")/.." add -A
GIT_INDEX_FILE="$tmp_idx" git -C "$(dirname "$0")/.." write-tree >"$git_dir/hal-tested-tree"
SH
    cat >"$r/home/.local/bin/hal" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "hal:$*" >>"$BATS_TEST_TMPDIR/gate.log"
SH
    chmod +x "$r/tests/run" "$r/home/.local/bin/hal"
    git -C "$r" init -q -b main
    git -C "$r" config user.email test@example.com
    git -C "$r" config user.name test
    git -C "$r" add -A && git -C "$r" commit -q -m "chore: init"
    printf '// ui edit\n' >"$r/home/.config/quickshell/test.qml"

    : >"$BATS_TEST_TMPDIR/gate.log"
    run env -u HAL_GATE_LIVE -u HAL_FORCE_GATE -u HAL_GATE_NO_SANDBOX "$r/tests/gate"
    assert_status 0
    [[ "$(grep -c '^full-run$' "$BATS_TEST_TMPDIR/gate.log")" -eq 1 ]]
    ! grep -q '^hal:sandbox smoke' "$BATS_TEST_TMPDIR/gate.log"

    # Re-running gate on the identical stamped working tree skips full tests/run.
    run env -u HAL_GATE_LIVE -u HAL_FORCE_GATE -u HAL_GATE_NO_SANDBOX "$r/tests/gate"
    assert_status 0
    [[ "$(grep -c '^full-run$' "$BATS_TEST_TMPDIR/gate.log")" -eq 1 ]]

    # Passing --live runs hal sandbox smoke when Hyprland and qs exist (stubbed on PATH).
    mkdir -p "$BATS_TEST_TMPDIR/fakebin"
    printf '#!/usr/bin/env sh\nexit 0\n' >"$BATS_TEST_TMPDIR/fakebin/Hyprland"
    printf '#!/usr/bin/env sh\nexit 0\n' >"$BATS_TEST_TMPDIR/fakebin/qs"
    chmod +x "$BATS_TEST_TMPDIR/fakebin/Hyprland" "$BATS_TEST_TMPDIR/fakebin/qs"
    run env -u HAL_GATE_NO_SANDBOX PATH="$BATS_TEST_TMPDIR/fakebin:$PATH" "$r/tests/gate" --live
    assert_status 0
    grep -q '^hal:sandbox smoke --repo ' "$BATS_TEST_TMPDIR/gate.log"
}
