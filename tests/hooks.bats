#!/usr/bin/env bats
# The git hooks in .githooks accept the repo's commit messages and refuse the rest.

load helpers

msg() {
    printf '%s\n' "$@" >"$BATS_TEST_TMPDIR/msg"
    run "$REPO/.githooks/commit-msg" "$BATS_TEST_TMPDIR/msg"
}

@test "commit-msg accepts the repo's convention" {
    msg "sysupdate, sysclean: a step's line always one line"
    assert_status 0
    msg "hot corners: the panel opens on a dwell" "" "Why it waits." "# a comment git strips"
    assert_status 0
    msg "Merge branch 'main' of github.com:x/y"
    assert_status 0
}

@test "commit-msg refuses a subject without an area, too long or ending in a full stop" {
    msg "fixed focus bug on click"
    assert_status 1
    msg "Area: uppercase area"
    assert_status 1
    msg "area: this subject line is deliberately longer than seventy-two characters total"
    assert_status 1
    msg "area: ends with a period."
    assert_status 1
    msg "area: valid subject" "body without a blank line"
    assert_status 1
}

@test "commit-msg refuses AI attribution" {
    msg "bar: the clock" "" "Co-Authored-By: AI Bot <bot@example.com>"
    assert_status 1
    msg "bar: the clock" "" "Generated with AI Code"
    assert_status 1
}

@test "commit-msg --pr enforces squash-merge (#N) length, rejects fixup/period, and checks PR body" {
    pr_msg() {
        printf '%s\n' "$@" >"$BATS_TEST_TMPDIR/pr-msg"
        run "$REPO/.githooks/commit-msg" --pr "$BATS_TEST_TMPDIR/pr-msg"
    }

    # A 69-char PR title passes raw commit-msg alone, but overflows 72 chars once GitHub adds " (#107)".
    local title69="displays: reflow layout on scale, mode, and transform changes cleanly"
    ((${#title69} == 69))
    msg "$title69"
    assert_status 0
    pr_msg "$title69 (#107)" "" "Ticket: HAL-232"
    assert_status 1

    # 65-char title + " (#107)" = 72 chars passes (with CRLF PR body like GitHub emits).
    local title65="displays: reflow layout on scale, mode, and transform changes now"
    ((${#title65} == 65))
    printf '%s (#107)\r\n\r\n<!-- template comment -->\r\nTicket: HAL-232\r\n' "$title65" >"$BATS_TEST_TMPDIR/pr-msg"
    run "$REPO/.githooks/commit-msg" --pr "$BATS_TEST_TMPDIR/pr-msg"
    assert_status 0

    # Trailing period before " (#107)" is caught even though the full subject ends in ")".
    pr_msg "bar: fix clock. (#107)"
    assert_status 1

    # fixup!/squash!/amend!/Merge titles are rejected for PRs (allowed only for local commits).
    pr_msg "fixup! bar: the clock (#107)"
    assert_status 1
    pr_msg "squash! bar: the clock (#107)"
    assert_status 1
    pr_msg "amend! bar: the clock (#107)"
    assert_status 1
    pr_msg "Merge branch 'main' (#107)"
    assert_status 1

    # AI attribution in CRLF PR body is rejected.
    printf 'bar: the clock (#107)\r\n\r\nCo-Authored-By: Claude <noreply@anthropic.com>\r\n' >"$BATS_TEST_TMPDIR/pr-msg"
    run "$REPO/.githooks/commit-msg" --pr "$BATS_TEST_TMPDIR/pr-msg"
    assert_status 1
}

@test "every commit since the hooks came in follows the convention" {
    # CI checks pushed commits; this catches a commit made with --no-verify.
    local first range
    first="$(git -C "$REPO" log --format=%H --diff-filter=A -- .githooks/commit-msg | tail -1)"
    [[ -n "$first" ]] || skip "the hook is not committed yet"
    if git -C "$REPO" rev-parse --verify --quiet "$first~1" >/dev/null; then
        range="$first~1..HEAD"
    else
        range="HEAD"
    fi
    run "$REPO/.githooks/commit-msg" --check-commits "$REPO" "$range"
    assert_status 0
}

@test "tests/run auto-configures core.hooksPath on fresh clones without clobbering custom hooks" {
    local clone="$BATS_TEST_TMPDIR/clone"
    mkdir -p "$clone/.githooks" "$clone/tests"
    cp "$REPO/tests/run" "$clone/tests/run"
    cat >"$clone/tests/smoke.bats" <<'EOF'
#!/usr/bin/env bats
@test "ok" { true; }
EOF
    git init -q --initial-branch=main "$clone"
    git -C "$clone" config --unset core.hooksPath 2>/dev/null || true

    # Pre-commit staged runs must not touch core.hooksPath.
    run env HAL_PRE_COMMIT_RUNNING=1 "$clone/tests/run" smoke
    assert_status 0
    ! git -C "$clone" config --local --get core.hooksPath >/dev/null 2>&1 ||
        fail "HAL_PRE_COMMIT_RUNNING=1 unexpectedly wrote core.hooksPath"

    # Normal run on a fresh clone configures core.hooksPath=.githooks.
    run env -u HAL_PRE_COMMIT_RUNNING "$clone/tests/run" smoke
    assert_status 0
    [[ "$(git -C "$clone" config --local --get core.hooksPath)" == ".githooks" ]] ||
        fail "tests/run did not configure core.hooksPath=.githooks"

    # Explicit user configuration is preserved.
    git -C "$clone" config core.hooksPath /custom/hooks
    run env -u HAL_PRE_COMMIT_RUNNING "$clone/tests/run" smoke
    assert_status 0
    [[ "$(git -C "$clone" config --local --get core.hooksPath)" == "/custom/hooks" ]] ||
        fail "tests/run overwrote custom core.hooksPath"
}

@test "pre-commit isolates GIT_* env vars and guards against recursive commits in tests" {
    # Re-entrancy guard exits immediately without invoking tests/run.
    run env HAL_PRE_COMMIT_RUNNING=1 "$REPO/.githooks/pre-commit"
    assert_status 0

    # Running pre-commit on a repo whose tests/run creates and commits in a temp repo
    # must not leak GIT_DIR/GIT_INDEX_FILE/GIT_WORK_TREE or recurse into pre-commit.
    local outer="$BATS_TEST_TMPDIR/outer"
    mkdir -p "$outer/.githooks" "$outer/tests"
    cp "$REPO/.githooks/pre-commit" "$outer/.githooks/pre-commit"
    cat >"$outer/tests/run" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ -z "${GIT_DIR:-}" && -z "${GIT_INDEX_FILE:-}" && -z "${GIT_WORK_TREE:-}" ]] || {
    echo "leaked GIT env: GIT_DIR=${GIT_DIR:-} GIT_INDEX_FILE=${GIT_INDEX_FILE:-} GIT_WORK_TREE=${GIT_WORK_TREE:-}" >&2
    exit 1
}
# Staged repo git queries still work via the isolated stage .git.
[[ -n "$(git -C "$(dirname "$0")/.." ls-files)" ]]
# Committing inside an unrelated temp repo works without touching outer index or recursing.
inner="$(mktemp -d)"
trap 'rm -rf "$inner"' EXIT
git init -q --initial-branch=main "$inner"
git -C "$inner" config user.email "test@example.com"
git -C "$inner" config user.name "Test"
printf 'ok\n' >"$inner/f.txt"
git -C "$inner" add f.txt
git -C "$inner" commit -q -m "inner commit"
EOF
    chmod +x "$outer/.githooks/pre-commit" "$outer/tests/run"

    git init -q --initial-branch=main "$outer"
    git -C "$outer" config user.email "test@example.com"
    git -C "$outer" config user.name "Test"
    git -C "$outer" config core.hooksPath .githooks
    git -C "$outer" add -A
    run env -u HAL_PRE_COMMIT_RUNNING git -C "$outer" commit -q -m "hooks: initial"
    assert_status 0
    [[ "$(git -C "$outer" status --porcelain)" == "" ]] || fail "outer repo index was dirtied by inner test commit"
}

@test "pre-commit skips duplicate run only when exact staged tree passed full tests/run" {
    local repo="$BATS_TEST_TMPDIR/stamp-repo"
    local log="$BATS_TEST_TMPDIR/runs.log"
    mkdir -p "$repo/.githooks" "$repo/tests"
    cp "$REPO/.githooks/pre-commit" "$repo/.githooks/pre-commit"
    cp "$REPO/tests/run" "$repo/tests/run"
    cat >"$repo/tests/smoke.bats" <<EOF
#!/usr/bin/env bats
@test "ok" { echo run >>"$log"; }
EOF
    git init -q --initial-branch=main "$repo"
    git -C "$repo" config user.email "test@example.com"
    git -C "$repo" config user.name "Test"
    git -C "$repo" config core.hooksPath .githooks
    printf 'v1\n' >"$repo/app.txt"
    git -C "$repo" add -A

    # Partial/filtered runs must not stamp hal-tested-tree.
    run env -u HAL_PRE_COMMIT_RUNNING "$repo/tests/run" smoke
    assert_status 0
    [[ ! -f "$repo/.git/hal-tested-tree" ]] || fail "partial suite run stamped hal-tested-tree"

    # Full run stamps the exact working-tree hash so the matching commit skips re-running.
    : >"$log"
    run env -u HAL_PRE_COMMIT_RUNNING "$repo/tests/run"
    assert_status 0
    [[ "$(wc -l <"$log")" -eq 1 ]] || fail "expected 1 run from tests/run"
    run env -u HAL_PRE_COMMIT_RUNNING git -C "$repo" commit -q -m "hooks: initial"
    assert_status 0
    [[ "$(wc -l <"$log")" -eq 1 ]] || fail "pre-commit re-ran tests on identical stamped tree"

    # HAL_FORCE_PRE_COMMIT=1 bypasses the stamp.
    run env -u HAL_PRE_COMMIT_RUNNING HAL_FORCE_PRE_COMMIT=1 git -C "$repo" commit --amend --no-edit -q
    assert_status 0
    [[ "$(wc -l <"$log")" -eq 2 ]] || fail "HAL_FORCE_PRE_COMMIT=1 did not force pre-commit"

    # Any edit changes the staged tree hash and triggers pre-commit again.
    printf 'v2\n' >"$repo/app.txt"
    git -C "$repo" add app.txt
    run env -u HAL_PRE_COMMIT_RUNNING git -C "$repo" commit -q -m "hooks: update"
    assert_status 0
    [[ "$(wc -l <"$log")" -eq 3 ]] || fail "pre-commit skipped tests after file changed"
}

@test "pre-push skips pure branch deletions and invokes tests/gate on pushes" {
    local repo="$BATS_TEST_TMPDIR/pre-push-repo"
    local marker="$BATS_TEST_TMPDIR/gate.ran"
    mkdir -p "$repo/.githooks" "$repo/tests"
    cp "$REPO/.githooks/pre-push" "$repo/.githooks/pre-push"
    chmod +x "$repo/.githooks/pre-push"
    printf '#!/usr/bin/env bash\nset -euo pipefail\nprintf "ran git_dir=%%s\\n" "${GIT_DIR:-}" >>"%s"\n' "$marker" >"$repo/tests/gate"
    chmod +x "$repo/tests/gate"
    git init -q --initial-branch=main "$repo"

    # Pure deletion (all-zero local sha) skips gate.
    run bash -c 'cd "$1" && printf "%s\n" "(delete) 0000000000000000000000000000000000000000 refs/heads/old 1111111111111111111111111111111111111111" | env -u HAL_PRE_PUSH_RUNNING .githooks/pre-push origin git@example:x/y' _ "$repo"
    assert_status 0
    [[ ! -f "$marker" ]] || fail "pre-push ran gate on branch deletion"

    # Non-zero push invokes tests/gate and strips GIT_DIR so nested test git repos cannot corrupt the parent.
    run bash -c 'cd "$1" && printf "%s\n" "refs/heads/main 1111111111111111111111111111111111111111 refs/heads/main 0000000000000000000000000000000000000000" | env -u HAL_PRE_PUSH_RUNNING GIT_DIR="$1/.git" .githooks/pre-push origin git@example:x/y' _ "$repo"
    assert_status 0
    grep -q '^ran git_dir=$' "$marker" || fail "pre-push did not strip GIT_DIR before invoking tests/gate"
}
