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
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree --labels allow-baseline-change
    assert_status 0
    git -C "$r" checkout -- tests/baselines.json

    rm "$r/tests/sample.bats"
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"removed 1 test case"* ]]
    run "$REPO/tests/pr-guard" --repo "$r" --base main --working-tree --labels allow-baseline-change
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
