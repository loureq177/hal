# shellcheck shell=bash
# Self-update and restow helpers (sourced by libexec/hal/sysupdate and install.sh).
# Tracks origin/main via fast-forward merge, applies only changed targets, and reloads live components.

hal_find_repo() {
    local resolved candidate fallback
    if [[ -n "${HAL_REPO:-}" ]]; then
        [[ -e "$HAL_REPO/.git" && -f "$HAL_REPO/home/.local/bin/hal" ]] || return 1
        printf '%s\n' "$HAL_REPO"
        return 0
    fi
    if [[ -e "$HOME/.local/bin/hal" ]]; then
        resolved=$(readlink -f "$HOME/.local/bin/hal" 2>/dev/null || true)
        if [[ "$resolved" == */home/.local/bin/hal ]]; then
            candidate=${resolved%/home/.local/bin/hal}
            [[ -e "$candidate/.git" ]] && { printf '%s\n' "$candidate"; return 0; }
        fi
    fi
    fallback="${XDG_DATA_HOME:-$HOME/.local/share}/hal"
    [[ -e "$fallback/.git" && -f "$fallback/home/.local/bin/hal" ]] || return 1
    printf '%s\n' "$fallback"
}

_hal_preserve_local_file() {
    local src=$1 dest=$2
    [[ -L "$dest" || ! -e "$dest" ]] || return 0
    mkdir -p "$(dirname "$dest")"
    if [[ -e "$dest" ]]; then
        cp --remove-destination "$(readlink -f "$dest")" "$dest"
    elif [[ -f "$src" ]]; then
        cp -f "$src" "$dest"
    fi
}

_hal_apply_stow_plan() {
    local target_home=$1 plan=$2 verbose=${3:-0} line rel dest link_target tmp
    local -a mkdirs=() unlinks=() rmdirs=() link_rels=()
    local -A desired=()
    _HAL_STOW_CHANGES=0

    while IFS= read -r line; do
        case $line in
        "MKDIR: "*)
            mkdirs+=("${line#MKDIR: }")
            ;;
        "LINK: "*)
            rel=${line#LINK: }
            link_target=${rel#* => }
            rel=${rel%% => *}
            link_target=${link_target% \(reverts previous action\)}
            if [[ -z "${desired[$rel]+x}" ]]; then
                link_rels+=("$rel")
            fi
            desired["$rel"]=$link_target
            ;;
        "UNLINK: "*)
            unlinks+=("${line#UNLINK: }")
            ;;
        "RMDIR: "*)
            rmdirs+=("${line#RMDIR: }")
            ;;
        esac
    done <<<"$plan"

    for rel in "${mkdirs[@]}"; do
        dest="$target_home/$rel"
        [[ -d "$dest" && ! -L "$dest" ]] && continue
        [[ -L "$dest" ]] && rm -f "$dest"
        mkdir -p "$dest"
        _HAL_STOW_CHANGES=$((_HAL_STOW_CHANGES + 1))
        ((verbose)) && printf 'MKDIR: %s\n' "$rel"
    done

    for rel in "${link_rels[@]}"; do
        dest="$target_home/$rel"
        link_target=${desired[$rel]}
        if [[ -L "$dest" && "$(readlink "$dest")" == "$link_target" ]]; then
            continue
        fi
        mkdir -p "$(dirname "$dest")"
        tmp=$(mktemp -u "$(dirname "$dest")/.hal-link.XXXXXX")
        ln -s "$link_target" "$tmp"
        mv -Tf "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
        _HAL_STOW_CHANGES=$((_HAL_STOW_CHANGES + 1))
        ((verbose)) && printf 'LINK: %s => %s\n' "$rel" "$link_target"
    done

    for rel in "${unlinks[@]}"; do
        [[ -n "${desired[$rel]+x}" ]] && continue
        dest="$target_home/$rel"
        if [[ -L "$dest" ]]; then
            rm -f "$dest"
            _HAL_STOW_CHANGES=$((_HAL_STOW_CHANGES + 1))
            ((verbose)) && printf 'UNLINK: %s\n' "$rel"
        fi
    done

    for rel in "${rmdirs[@]}"; do
        rmdir "$target_home/$rel" 2>/dev/null || true
    done
}

# Shared by install.sh and hal_self_update so machine-local migration and stow stay in sync.
hal_restow_home() {
    local repo=$1 verbose=${2:-0} cfg_dir="${XDG_CONFIG_HOME:-$HOME/.config}" rendered moved name plan

    mkdir -p "$HOME/.config" "$HOME/.local/share" "$HOME/.local/state" \
        "$HOME/.local/bin" "$HOME/.local/libexec/hal" "$HOME/.cache"
    _hal_preserve_local_file "$repo/home/.config/hypr/hyprsunset.conf.example" "$cfg_dir/hypr/hyprsunset.conf"
    _hal_preserve_local_file "$repo/home/.config/mimeapps.list" "$cfg_dir/mimeapps.list"
    _hal_preserve_local_file "$repo/home/.config/ui/ui.toml" "$cfg_dir/ui/ui.toml"
    for rendered in \
        ui/ui.sh hypr/ui.lua hypr/hyprtoolkit.conf \
        nvim/after/plugin/ui.lua gtk-3.0/gtk.css gtk-4.0/gtk.css \
        qt6ct/qt6ct.conf qt6ct/colors/ui.conf ghostty/ui.conf quickshell/ui.json \
        git/delta-ui.conf btop/themes/hal.theme vimium-c.json; do
        [[ -L "$cfg_dir/$rendered" ]] && rm -f "$cfg_dir/$rendered"
    done
    for moved in "$repo"/home/.local/libexec/hal/*; do
        [[ -e "$moved" ]] || continue
        name=$(basename "$moved")
        [[ -L "$HOME/.local/bin/$name" && ! -e "$HOME/.local/bin/$name" ]] && rm -f "$HOME/.local/bin/$name"
    done
    [[ -L "$cfg_dir/hypr/hyprland/specials.lua" && ! -e "$cfg_dir/hypr/hyprland/specials.lua" ]] && rm -f "$cfg_dir/hypr/hyprland/specials.lua"
    # Simulate first via Stow (honoring .stowrc ignores and conflict checks), then reconcile
    # symlinks atomically in place so live configs never vanish mid-session.
    if ! plan=$(cd "$repo" && stow --simulate --verbose=2 --restow --target "$HOME" home 2>&1); then
        printf '%s\n' "$plan" >&2
        local live=""
        live=$(hal_find_repo 2>/dev/null || true)
        if [[ -n "$live" && "$(realpath "$live" 2>/dev/null)" != "$(realpath "$repo" 2>/dev/null)" ]]; then
            echo "stow conflict (~ is stowed from $live; run $live/install.sh or swap with hal_swap_home)"
        else
            echo "stow conflict (move conflicting files aside)"
        fi
        return 1
    fi
    _hal_apply_stow_plan "$HOME" "$plan" "$verbose"
}

# Safely swaps the stowed checkout to `target_repo` without letting Hyprland's
# autoreload watch see an unlinked hyprland.lua mid-swap, rolling back on error.
hal_swap_home() {
    local target live paused=0
    target=$(realpath "${1:-$PWD}") || return 1
    [[ -d "$target/home" ]] || { echo "not a hal checkout: $target" >&2; return 1; }
    live=$(hal_find_repo 2>/dev/null || true)
    [[ -n "$live" ]] && live=$(realpath "$live")

    if [[ -z "$live" || "$live" == "$target" ]]; then
        hal_restow_home "$target"
        return $?
    fi

    if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]] && command -v hyprctl >/dev/null 2>&1; then
        if hyprctl eval 'hl.config({ misc = { disable_autoreload = true } })' >/dev/null 2>&1; then
            paused=1
        fi
    fi

    if ! (cd "$live" && stow -D --target "$HOME" home); then
        if ((paused)); then hyprctl reload >/dev/null 2>&1 || true; fi
        return 1
    fi
    if ! hal_restow_home "$target"; then
        hal_restow_home "$live" >/dev/null 2>&1 || true
        if ((paused)); then hyprctl reload >/dev/null 2>&1 || true; fi
        return 1
    fi
    if ((paused)); then
        hyprctl eval 'hl.config({ misc = { disable_autoreload = false } })' >/dev/null 2>&1 || true
    fi
}

_hal_any_changed() {
    local pattern=$1 path
    for path in "${_HAL_CHANGED[@]}"; do
        [[ "$path" =~ $pattern ]] && return 0
    done
    return 1
}

_hal_pending_has() { [[ -n "${_HAL_PENDING[$1]+x}" ]]; }
_hal_need() { _hal_pending_has "$1" || _hal_any_changed "$2" || return 1; _HAL_DID_WORK=1; }
_hal_fail_step() { _HAL_NEXT_PENDING[$1]=1; _HAL_WARNS+=("$2"); }
_hal_ensure_sudo() { sudo -n true 2>/dev/null || { [[ -t 0 ]] && sudo -v && sudo -n true 2>/dev/null; }; }

_hal_read_state() {
    local dir="${XDG_STATE_HOME:-$HOME/.local/state}/hal" step
    _HAL_SYNCED_REV=$([[ -r "$dir/synced-rev" ]] && tr -d '[:space:]' <"$dir/synced-rev" || true)
    _HAL_PENDING=()
    [[ -r "$dir/pending" ]] && while IFS= read -r step; do [[ -n "$step" ]] && _HAL_PENDING[$step]=1; done <"$dir/pending"
}

_hal_write_state() {
    local dir="${XDG_STATE_HOME:-$HOME/.local/state}/hal"
    mkdir -p "$dir"; printf '%s\n' "$1" >"$dir/synced-rev"
    if ((${#_HAL_NEXT_PENDING[@]})); then printf '%s\n' "${!_HAL_NEXT_PENDING[@]}" | sort >"$dir/pending"; else rm -f "$dir/pending"; fi
}

_hal_system_drifted() {
    local repo=$1 root=${HAL_SYSTEM_ROOT:-} dev nvidia=0 amd=0 src rel
    root=${root%/}
    if command -v pacman >/dev/null 2>&1 && [[ -f "$repo/packages.txt" ]]; then
        local -a pkgs=()
        mapfile -t pkgs < <(pkglist "$repo/packages.txt"; compgen -G "/sys/class/power_supply/BAT*" >/dev/null 2>&1 && [[ -f "$repo/packages-laptop.txt" ]] && pkglist "$repo/packages-laptop.txt")
        ((${#pkgs[@]} > 0)) && ! pacman -T "${pkgs[@]}" >/dev/null 2>&1 && return 0
    fi
    [[ -d "$repo/etc" ]] || return 1
    for dev in "${PCI_DEVICES_DIR:-/sys/bus/pci/devices}"/*; do
        [[ -f "$dev/class" && -f "$dev/vendor" && "$(<"$dev/class")" == 0x03* ]] || continue
        [[ "$(<"$dev/vendor")" == 0x10de ]] && nvidia=1; [[ "$(<"$dev/vendor")" == 0x1002 ]] && amd=1
    done
    while IFS= read -r -d '' src; do
        rel=${src#"$repo"/}
        case "$rel" in etc/*nvidia* | etc/systemd/system/suspend-settle.service) ((nvidia)) || continue ;; etc/udev/rules.d/70-gpu-boost.rules) ((amd)) || continue ;; esac
        [[ -f "$root/$rel" ]] && cmp -s "$src" "$root/$rel" || return 0
    done < <(find "$repo/etc" -type f -print0)
    return 1
}

# Pre-flight check for interactive `hal update --self` before run_tasks claims stdin/stdout.
hal_needs_sudo() {
    local repo=$1 base target _HAL_SYNCED_REV=""
    local -A _HAL_PENDING=()
    _hal_read_state
    _hal_pending_has system || _hal_pending_has pkgbuilds || _hal_system_drifted "$repo" && return 0
    [[ "$(git -C "$repo" symbolic-ref --quiet --short HEAD 2>/dev/null || true)" == "main" && -z "$(git -C "$repo" status --porcelain --untracked-files=no 2>/dev/null || true)" ]] || return 1
    GIT_TERMINAL_PROMPT=0 git -C "$repo" fetch --quiet --tags origin main || return 1
    _HAL_FETCHED=1
    base=$(git -C "$repo" rev-parse HEAD) && target=$(git -C "$repo" rev-parse origin/main) || return 1
    [[ -n "$_HAL_SYNCED_REV" ]] && git -C "$repo" merge-base --is-ancestor "$_HAL_SYNCED_REV" "$target" 2>/dev/null && base=$_HAL_SYNCED_REV
    [[ "$base" != "$target" ]] && git -C "$repo" diff --name-only "$base" "$target" | grep -qE '^(packages(-laptop)?\.txt|etc/|install\.sh|home/\.local/share/pkgbuilds/)'
}

_hal_sync_units() {
    local repo=$1 unit base
    command -v systemctl >/dev/null 2>&1 || return 0
    systemctl --user daemon-reload 2>/dev/null || true
    while IFS= read -r unit; do
        base=$(basename "$unit")
        [[ "$base" == *@.* || "$base" == "shell-debug.service" ]] && continue
        if [[ "$base" == *.timer || "$base" == *.path ]]; then
            systemctl --user enable --now "$base" 2>/dev/null || true
        else
            systemctl --user enable "$base" 2>/dev/null || true
        fi
    done < <(grep -l '^\[Install\]' "$repo"/home/.config/systemd/user/*.{timer,service,socket,path} 2>/dev/null | sort)
}

_hal_sync_runtimes() {
    local repo=$1 data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
    [[ -x "$repo/install.sh" ]] && command -v uv >/dev/null 2>&1 || return 0

    if [[ ! -x "$data_home/hal/mcp-venv/bin/python" ]] || _hal_need mcp '^(install\.sh|home/[.]local/lib/hal/mcp_server[.]py|home/[.]local/bin/hal)$'; then
        _HAL_DID_WORK=1; task_status "Syncing MCP runtime"
        "$repo/install.sh" --only mcp ||
            _hal_fail_step mcp "MCP runtime sync failed — run: $repo/install.sh --only mcp"
    fi

    if [[ -d "$data_home/parakeet" || ! -x "$data_home/hal/dictation-venv/bin/python" ]] || _hal_need dictation '^(install\.sh|home/[.]local/libexec/hal/dictation|home/[.]local/lib/dotfiles/dictation-model[.]py)$'; then
        _HAL_DID_WORK=1; task_status "Syncing dictation runtime"
        "$repo/install.sh" --only dictation ||
            _hal_fail_step dictation "dictation runtime sync failed — run: $repo/install.sh --only dictation"
    fi
}

_hal_apply_changes() {
    local repo=$1 cfg_dir="${XDG_CONFIG_HOME:-$HOME/.config}" did_apps=0 did_ui=0
    task_status "Linking home/"
    hal_restow_home "$repo" || return 1
    ((_HAL_STOW_CHANGES > 0)) && _HAL_DID_WORK=1
    if _hal_need system '^(packages(-laptop)?\.txt|etc/|install\.sh)' || _hal_system_drifted "$repo"; then
        _HAL_DID_WORK=1; task_status "Syncing system config"
        if _hal_ensure_sudo; then
            sudo -n env XDG_CONFIG_HOME="$cfg_dir" "$repo/install.sh" --system --account "$USER" --no-upgrade --no-autologin ||
                _hal_fail_step system "system config sync failed — run: sudo $repo/install.sh --system --account $USER --no-upgrade --no-autologin"
        else
            _hal_fail_step system "system files changed — run: sudo $repo/install.sh --system --account $USER --no-upgrade --no-autologin"
        fi
    fi
    if command -v flatpak >/dev/null 2>&1 && _hal_need flatpak '^flatpak\.txt$'; then
        task_status "Syncing Flatpaks"
        pkglist "$repo/flatpak.txt" | xargs -r -d '\n' flatpak install --user -y --or-update flathub ||
            _hal_fail_step flatpak "Flatpak sync failed"
    fi
    if [[ -x "$repo/install.sh" ]] && command -v makepkg >/dev/null 2>&1 && _hal_need pkgbuilds '^home/\.local/share/pkgbuilds/'; then
        task_status "Syncing PKGBUILDs"
        if _hal_ensure_sudo; then
            if ! "$repo/install.sh" --only pkgbuilds || { declare -F pkgbuild_sync_installed >/dev/null && ! (export PKGBUILDS_DIR="$repo/home/.local/share/pkgbuilds"; pkgbuild_sync_installed && ((PKGBUILD_FAILED == 0))); }; then
                _hal_fail_step pkgbuilds "PKGBUILDs sync failed — run: $repo/install.sh --only pkgbuilds"
            fi
        else
            _hal_fail_step pkgbuilds "PKGBUILDs changed — run: $repo/install.sh --only pkgbuilds"
        fi
    fi
    if [[ -f "$cfg_dir/apps/apps.toml" ]] && _hal_need apps '^(home/\.config/apps/|home/\.local/libexec/hal/apply-apps)'; then
        task_status "Rendering apps"
        if "$HOME/.local/libexec/hal/apply-apps" --no-reload; then did_apps=1; else _hal_fail_step apps "apply-apps failed"; fi
    fi
    if _hal_need ui '^(home/\.config/ui/|home/\.local/libexec/hal/apply-ui)'; then
        task_status "Rendering UI"
        if "$HOME/.local/libexec/hal/apply-ui" --no-reload; then did_ui=1; else _hal_fail_step ui "apply-ui failed"; fi
    fi
    _hal_sync_runtimes "$repo"
    if _hal_need units '^home/\.config/systemd/user/'; then
        task_status "Syncing user units"
        _hal_sync_units "$repo"
    fi
    if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
        local lock_marker="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/quickshell-locked"
        if [[ -e "$lock_marker" ]]; then
            if ((did_apps || did_ui)) || _hal_pending_has reload || _hal_any_changed '^home/\.config/(hypr|quickshell)/'; then
                _hal_fail_step reload "session is locked — skipped reload; run 'hal reload all' after unlocking"
            fi
        else
            if ((did_apps || did_ui)) || _hal_need reload '^home/\.config/hypr/'; then
                task_status "Reloading Hyprland"
                command -v hyprctl >/dev/null 2>&1 && hyprctl reload >/dev/null 2>&1 || true
            fi
            if ((did_apps || did_ui)) || _hal_need reload '^home/\.config/quickshell/'; then
                task_status "Reloading Quickshell"
                command -v systemctl >/dev/null 2>&1 && systemctl --user restart quickshell.service >/dev/null 2>&1 || true
            fi
        fi
    elif _hal_pending_has reload; then
        _HAL_NEXT_PENDING[reload]=1
    fi
}

hal_self_update() {
    local repo branch dirty old_rev target_rev diff_base old_ver new_ver count plural summary entries sha subject shown=0 warn
    local -a _HAL_CHANGED=() _HAL_WARNS=()
    local -A _HAL_PENDING=() _HAL_NEXT_PENDING=()
    local _HAL_SYNCED_REV="" _HAL_DID_WORK=0 _HAL_STOW_CHANGES=0

    repo=$(hal_find_repo) || { echo "⚠ checkout not found (skipped)"; return 0; }
    command -v git >/dev/null 2>&1 || { echo "⚠ git not installed (skipped)"; return 0; }
    git -C "$repo" remote get-url origin >/dev/null 2>&1 || { echo "⚠ no origin remote (skipped)"; return 0; }

    branch=$(git -C "$repo" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
    [[ "$branch" == "main" ]] || { echo "⚠ on ${branch:-detached HEAD} (skipped)"; return 0; }
    dirty=$(git -C "$repo" status --porcelain --untracked-files=no 2>/dev/null || true)
    [[ -z "$dirty" ]] || { echo "⚠ dirty working tree (skipped)"; return 0; }

    if ((${_HAL_FETCHED:-0} == 0)); then
        task_status "Checking origin/main"
        GIT_TERMINAL_PROMPT=0 git -C "$repo" fetch --quiet --tags origin main || return 1
    fi
    old_rev=$(git -C "$repo" rev-parse HEAD) || return 1
    target_rev=$(git -C "$repo" rev-parse origin/main) || return 1
    old_ver=$([[ -r "$repo/VERSION" ]] && tr -d '[:space:]' <"$repo/VERSION" || true)
    _hal_read_state

    if [[ "$old_rev" == "$target_rev" ]]; then
        if [[ -n "$_HAL_SYNCED_REV" && "$_HAL_SYNCED_REV" != "$target_rev" ]]; then
            if git -C "$repo" merge-base --is-ancestor "$_HAL_SYNCED_REV" "$target_rev" 2>/dev/null; then
                mapfile -t _HAL_CHANGED < <(git -C "$repo" diff --name-only "$_HAL_SYNCED_REV" "$target_rev")
            else
                mapfile -t _HAL_CHANGED < <(git -C "$repo" ls-files)
            fi
            ((${#_HAL_CHANGED[@]} > 0)) && _HAL_DID_WORK=1
        fi
        _hal_apply_changes "$repo" || return 1
        _hal_write_state "$target_rev"
        for warn in "${_HAL_WARNS[@]}"; do
            task_detail "$(printf '%s⚠ %s%s' "$_C_YELLOW" "$warn" "$_C_NC")"
            [[ -n "${TASKS_DIR:-}" ]] && printf '%s\n' "$warn" >>"$TASKS_DIR/hal.attention"
        done
        if ((${#_HAL_WARNS[@]} > 0 || ${#_HAL_NEXT_PENDING[@]} > 0)); then
            echo "⚠ Pending sync${old_ver:+ (v$old_ver)}"
        elif ((_HAL_DID_WORK)); then
            echo "Synced${old_ver:+ (v$old_ver)}"
        else
            echo "Up to date${old_ver:+ (v$old_ver)}"
        fi
        return 0
    fi
    if ! git -C "$repo" merge-base --is-ancestor "$old_rev" "$target_rev"; then
        echo "⚠ local main diverged (skipped)"
        return 0
    fi

    task_status "Pulling changes"
    git -C "$repo" merge --ff-only --quiet "$target_rev" || return 1
    new_ver=$([[ -r "$repo/VERSION" ]] && tr -d '[:space:]' <"$repo/VERSION" || true)
    diff_base=$old_rev
    [[ -n "$_HAL_SYNCED_REV" ]] && git -C "$repo" merge-base --is-ancestor "$_HAL_SYNCED_REV" "$target_rev" 2>/dev/null && diff_base=$_HAL_SYNCED_REV
    mapfile -t _HAL_CHANGED < <(git -C "$repo" diff --name-only "$diff_base" "$target_rev")
    count=$(git -C "$repo" rev-list --no-merges --count "$old_rev..$target_rev")
    ((count > 0)) || count=$(git -C "$repo" rev-list --count "$old_rev..$target_rev")

    entries=$(git -C "$repo" log --no-merges --format='%h%x09%s' "$old_rev..$target_rev")
    [[ -n "$entries" ]] || entries=$(git -C "$repo" log --format='%h%x09%s' "$old_rev..$target_rev")
    while IFS=$'\t' read -r sha subject; do
        [[ -n "$sha" ]] || continue
        task_detail "$(printf '%s  %s%s%s' "$sha" "$_C_DIM" "$subject" "$_C_NC")"
        shown=$((shown + 1))
        ((shown >= 10)) && break
    done <<<"$entries"
    ((count > shown)) && task_detail "$(printf '%s... and %d more%s' "$_C_DIM" $((count - shown)) "$_C_NC")"

    if ! _hal_apply_changes "$repo"; then
        # Roll back HEAD if restow failed so the next `hal update` retries cleanly instead of reporting "Up to date".
        git -C "$repo" reset --hard --quiet "$old_rev" || true
        return 1
    fi

    _hal_write_state "$target_rev"
    for warn in "${_HAL_WARNS[@]}"; do
        task_detail "$(printf '%s⚠ %s%s' "$_C_YELLOW" "$warn" "$_C_NC")"
        [[ -n "${TASKS_DIR:-}" ]] && printf '%s\n' "$warn" >>"$TASKS_DIR/hal.attention"
    done

    plural="commits"
    ((count == 1)) && plural="commit"
    if [[ -n "$old_ver" && -n "$new_ver" && "$old_ver" != "$new_ver" ]]; then
        summary="v$old_ver → v$new_ver ($count $plural)"
    else
        summary="${old_rev:0:7} → ${target_rev:0:7} ($count $plural)"
    fi
    ((${#_HAL_WARNS[@]} > 0)) && echo "⚠ $summary" || echo "$summary"
}
