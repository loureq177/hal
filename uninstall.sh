#!/usr/bin/env bash
# Uninstall hal links, user units, provisioned runtimes, and (optionally) /etc configs.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]:-$0}")"

source home/.local/lib/dotfiles/common.sh

MODE="all"
USER_ONLY=0
PURGE=0
DRY_RUN=0
YES=0
ACCOUNT=""

usage() {
    cat <<'EOF'
Usage: uninstall.sh [OPTIONS]
  --user-only     remove user links, units, and runtimes only (leave /etc alone)
  --purge         also remove user-owned configs (apps.toml, ui.toml, local.lua, prefs.json)
  --dry-run       show what would be removed without making changes
  -y, --yes       skip confirmation prompt
  -h, --help      show this help
EOF
}

parse_args() {
    while (($#)); do
        case "$1" in
        --system) MODE="system" ;;
        --account)
            ACCOUNT=${2:?--account needs a username}
            shift
            ;;
        --user-only) USER_ONLY=1 ;;
        --purge) PURGE=1 ;;
        --dry-run) DRY_RUN=1 ;;
        -y | --yes) YES=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            _log_error "Unknown argument: $1 (see --help)"
            exit 2
            ;;
        esac
        shift
    done
}

run_cmd() {
    if ((DRY_RUN)); then
        printf '  [dry-run] %s\n' "$*"
    else
        "$@"
    fi
}

remove_path() {
    local target="$1"
    [[ -e "$target" || -L "$target" ]] || return 0
    if ((DRY_RUN)); then
        printf '  [dry-run] rm -rf %s\n' "$target"
    else
        rm -rf "$target"
    fi
}

uninstall_user_units() {
    command -v systemctl >/dev/null 2>&1 || return 0
    _log_info "Disabling hal user systemd units..."
    local unit base
    while IFS= read -r unit; do
        base="$(basename "$unit")"
        [[ "$base" == *@.* ]] && continue
        run_cmd systemctl --user disable --now "$base" 2>/dev/null || true
    done < <(grep -l '^\[Install\]' home/.config/systemd/user/*.{timer,service,socket,path} 2>/dev/null | sort)
    for base in hypridle.service hyprpolkitagent.service app-com.mitchellh.ghostty.service hyprsunset.service; do
        run_cmd systemctl --user disable "$base" 2>/dev/null || true
    done
    run_cmd systemctl --user daemon-reload 2>/dev/null || true
}

uninstall_links() {
    _log_info "Unlinking home/ from ~..."
    if ((DRY_RUN)); then
        stow --simulate --verbose=1 -D --target "$HOME" home 2>&1 || true
    else
        stow -D --target "$HOME" home || _log_warn "Some links could not be unstowed."
    fi
}

uninstall_user_files() {
    local cfg_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
    local data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
    local state_home="${XDG_STATE_HOME:-$HOME/.local/state}"
    local rel skill_link

    _log_info "Removing hal runtimes and generated configs..."
    remove_path "$data_home/hal/mcp-venv"
    remove_path "$data_home/hal/dictation-venv"
    remove_path "$data_home/hal/dictation"
    remove_path "$data_home/parakeet"
    remove_path "$state_home/hal/synced-rev"
    remove_path "$state_home/hal/pending"
    for skill_link in "$HOME/.gemini/config/skills/hal" "$cfg_dir/opencode/skills/hal"; do
        if [[ -L "$skill_link" && "$(readlink "$skill_link")" == "$HOME/.agents/skills/hal" ]]; then
            remove_path "$skill_link"
        fi
    done
    if [[ -L "$HOME/.agents/skills/hal" && "$(readlink "$HOME/.agents/skills/hal")" == *home/.agents/skills/hal ]]; then
        remove_path "$HOME/.agents/skills/hal"
    elif [[ -d "$HOME/.agents/skills/hal" ]]; then
        run_cmd rmdir "$HOME/.agents/skills/hal" 2>/dev/null || true
    fi
    if [[ -f "$cfg_dir/ghostty/config" && ! -L "$cfg_dir/ghostty/config" && "$(<"$cfg_dir/ghostty/config")" == "config-file = arch.conf" ]]; then
        remove_path "$cfg_dir/ghostty/config"
    fi

    for rel in \
        ui/ui.sh hypr/ui.lua hypr/hyprtoolkit.conf \
        nvim/after/plugin/ui.lua gtk-3.0/gtk.css gtk-4.0/gtk.css \
        qt6ct/qt6ct.conf qt6ct/colors/ui.conf ghostty/ui.conf quickshell/ui.json \
        git/delta-ui.conf btop/themes/hal.theme vimium-c.json \
        apps/apps.lua apps/apps.json hyprland-mimeapps.list; do
        remove_path "$cfg_dir/$rel"
    done

    if ((PURGE)); then
        _log_info "Purging user-owned hal configs (--purge)..."
        for rel in apps/apps.toml ui/ui.toml hypr/local.lua hypr/hyprsunset.conf quickshell/prefs.json; do
            remove_path "$cfg_dir/$rel"
        done
    fi
}

restore_or_remove_etc() {
    local dest="$1" latest_bak=""
    [[ -e "$dest" || -L "$dest" ]] || return 0
    latest_bak=$(compgen -G "${dest}.dotfiles-bak-*" 2>/dev/null | sort | tail -n 1 || true)
    if [[ -n "$latest_bak" ]]; then
        run_cmd mv -f "$latest_bak" "$dest"
        ((DRY_RUN)) || _log_ok "Restored $dest from $latest_bak"
    else
        remove_path "$dest"
        ((DRY_RUN)) || _log_ok "Removed $dest"
    fi
}

uninstall_system() {
    local user="${ACCOUNT:-${SUDO_USER:-}}" root="${HAL_SYSTEM_ROOT:-}" src dest
    root=${root%/}
    if ((DRY_RUN == 0)) && [ "$(id -u)" -ne 0 ]; then
        _log_error "uninstall.sh --system runs as root."
        exit 1
    fi

    _log_info "Removing hal /etc configs..."
    while IFS= read -r -d '' src; do
        restore_or_remove_etc "$root/$src"
    done < <(find etc -type f -print0 | sort -z)

    dest="$root/etc/systemd/system/getty@tty1.service.d/autologin.conf"
    if [[ -f "$dest" && -n "$user" ]] && grep -q "login -f $user" "$dest" 2>/dev/null; then
        restore_or_remove_etc "$dest"
    fi
    if [[ -L "$root/etc/pacman.d/hooks/dbus-reload.hook" && "$(readlink "$root/etc/pacman.d/hooks/dbus-reload.hook")" == "/dev/null" ]]; then
        remove_path "$root/etc/pacman.d/hooks/dbus-reload.hook"
    fi
    if [ -d /run/systemd/system ] && ! systemd-detect-virt --quiet --chroot 2>/dev/null; then
        run_cmd systemctl disable suspend-settle.service 2>/dev/null || true
        run_cmd systemctl daemon-reload 2>/dev/null || true
        run_cmd udevadm control --reload-rules 2>/dev/null || true
    fi
}

main() {
    parse_args "$@"
    if [[ "$MODE" == "system" ]]; then
        uninstall_system
        return 0
    fi
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        _log_error "Do not run uninstall.sh as root/sudo directly."
        exit 1
    fi

    if [ -t 0 ] && ((YES == 0 && DRY_RUN == 0)); then
        _log_info "This removes hal symlinks, user units, runtimes, and generated configs"
        ((USER_ONLY == 0)) && printf '  · /etc configs installed by hal will be removed (or restored from backup)\n'
        ((PURGE == 1)) && printf '  · --purge: apps.toml, ui.toml, local.lua, and prefs.json will also be deleted\n'
        printf '  · installed pacman packages and this repo checkout are kept\n'
        printf '\n  Enter continues, Ctrl+C cancels.'
        read -r _
    fi

    uninstall_user_units
    uninstall_links
    uninstall_user_files

    if ((USER_ONLY == 0)); then
        if ((DRY_RUN)); then
            ACCOUNT="${ACCOUNT:-$USER}"
            uninstall_system
        else
            sudo env XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}" ./uninstall.sh --system --account "$USER"
        fi
    fi

    if ((DRY_RUN)); then
        _log_ok "Dry run complete (no files changed)."
    else
        _log_ok "hal uninstalled. Installed packages and $PWD were kept."
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
