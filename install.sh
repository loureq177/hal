#!/usr/bin/env bash
# Install or update hal on Arch Linux (full install, --system, --user, or --only STEP).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]:-$0}")"

source home/.local/lib/dotfiles/common.sh
source home/.local/lib/dotfiles/hal-update.sh
PKGBUILDS_DIR=$PWD/home/.local/share/pkgbuilds
source home/.local/lib/dotfiles/pkgbuilds.sh

MODE="all"
ONLY=""
ACCOUNT=""
NO_UPGRADE=0
DEFAULTS=0
DOTFILES=0
AUTOLOGIN=0
EXTRA_PKGS=()

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS] [PACKAGE...]
  --system          run root system setup only (packages, /etc)
  --account NAME    target login user for --system (default: $SUDO_USER)
  --user            run user setup only (pkgbuilds, links, runtimes, units)
  --only STEP       run one user step: dictation, links, units, pkgbuilds, dotfiles
  --no-upgrade      skip pacman -Syu before installing packages
  --defaults        reset apps.toml to the standard set, skip confirmation
  --dotfiles        also install .files (zsh, Ghostty, nvim and terminal tools)
  --autologin       configure getty@tty1 autologin (skipped if a display manager is enabled)
  -h, --help        show this help
EOF
}

parse_args() {
    while (($#)); do
        case "$1" in
        --system) MODE="system" ;;
        --user) MODE="user" ;;
        --account) ACCOUNT=${2:?--account needs a username}; shift ;;
        --only) MODE="only"; ONLY=${2:?--only needs a step name}; shift ;;
        --no-upgrade) NO_UPGRADE=1 ;;
        --defaults) DEFAULTS=1 ;;
        --dotfiles) DOTFILES=1 ;;
        --autologin) AUTOLOGIN=1 ;;
        -h | --help) usage; exit 0 ;;
        -*) _log_error "Unknown argument: $1 (see --help)"; exit 2 ;;
        *) EXTRA_PKGS+=("$1") ;;
        esac
        shift
    done
}

# Booted, not in a chroot (arch-chroot binds the host's /run): runtime changes apply immediately.
booted() { [ -d /run/systemd/system ] && ! systemd-detect-virt --quiet --chroot; }

has_gpu_vendor() {
    local want="$1" dev
    for dev in "${PCI_DEVICES_DIR:-/sys/bus/pci/devices}"/*; do
        [ -f "$dev/class" ] && [ -f "$dev/vendor" ] || continue
        case "$(<"$dev/class")" in
        0x03*) [ "$(<"$dev/vendor")" = "$want" ] && return 0 ;;
        esac
    done
    return 1
}

should_install_etc() {
    local src="$1" has_nvidia="$2" has_amd="$3"
    case "$src" in
    etc/modprobe.d/nvidia-display-sync.conf | etc/nvidia-clock-floor.sh | etc/systemd/system/nvidia-clock-floor.service | etc/udev/rules.d/90-nvidia-clock-floor.rules | etc/systemd/system/suspend-settle.service)
        [ "$has_nvidia" -eq 1 ]
        ;;
    etc/udev/rules.d/70-gpu-boost.rules)
        [ "$has_amd" -eq 1 ]
        ;;
    *) return 0 ;;
    esac
}

pac_install() {
    (($#)) || return 0
    pacman -S --noconfirm --needed "$@"
}

install_etc_file() {
    local src="$1" dest="$2" bk
    if [ -L "$dest" ]; then
        rm -f "$dest"
    elif [ -e "$dest" ]; then
        cmp -s "$src" "$dest" && return 0
        bk="${dest}.dotfiles-bak-$(date +%Y%m%d%H%M%S)"
        _log_warn "$dest differs — backing up to $bk"
        cp -a "$dest" "$bk"
    fi
    mkdir -p "$(dirname "$dest")"
    install -o root -g root -m 644 "$src" "$dest"
    _log_ok "Installed $dest"
}

setup_system() {
    local user="${ACCOUNT:-${SUDO_USER:-}}" root="${HAL_SYSTEM_ROOT:-}"
    root=${root%/}
    [ "$(id -u)" -eq 0 ] || { _log_error "install.sh --system runs as root: sudo ./install.sh --system --account NAME"; exit 1; }
    if [ -z "$user" ] || ! id "$user" &>/dev/null; then _log_error "--account names the target login user."; exit 2; fi

    if [ "$NO_UPGRADE" -eq 0 ]; then
        _log_info "Updating the system and installing official packages..."
        pacman -Syu --noconfirm
    else
        _log_info "Installing official packages (--no-upgrade)..."
    fi
    local -a pkgs=()
    mapfile -t pkgs < <(pkglist packages.txt)
    pac_install "${pkgs[@]}"
    _log_ok "Pacman packages installed."
    pac_install "${EXTRA_PKGS[@]}"

    if compgen -G "/sys/class/power_supply/BAT*" >/dev/null 2>&1; then
        _log_info "Detected laptop hardware (battery found). Installing laptop packages..."
        mapfile -t pkgs < <(pkglist packages-laptop.txt)
        pac_install "${pkgs[@]}"
        _log_ok "Laptop packages installed."
    fi

    if [ "$AUTOLOGIN" -eq 0 ]; then
        _log_info "Leaving getty@tty1 untouched (pass --autologin to enable tty1 autologin)."
    elif systemctl is-enabled --quiet display-manager.service 2>/dev/null; then
        _log_warn "An existing display manager is enabled; skipping tty1 autologin to avoid a conflict."
    else
        _log_info "Configuring autologin on tty1..."
        local autologin_conf
        autologin_conf=$(mktemp)
        cat >"$autologin_conf" <<EOF
[Service]
Type=simple
TTYReset=no
TTYVTDisallocate=no
ExecStart=
ExecStart=-/usr/bin/login -f $user
EOF
        install_etc_file "$autologin_conf" "$root/etc/systemd/system/getty@tty1.service.d/autologin.conf"
        rm -f "$autologin_conf"
        systemctl unmask getty@tty1.service
        systemctl enable getty@tty1.service || _log_warn "Failed to enable getty@tty1."
    fi

    _log_info "Installing system configs (/etc)..."
    local has_nvidia=0 has_amd=0 src
    has_gpu_vendor 0x10de && has_nvidia=1
    has_gpu_vendor 0x1002 && has_amd=1
    while IFS= read -r -d '' src; do
        should_install_etc "$src" "$has_nvidia" "$has_amd" || continue
        install_etc_file "$src" "$root/$src"
    done < <(find etc -type f -print0 | sort -z)
    rm -f "$root/etc/profile.d/hyprland-tty1.sh"
    # dbus-broker-launch reloads via inotify; the stock pacman hook's SIGHUP races and times out.
    mkdir -p "$root/etc/pacman.d/hooks"
    ln -sfn /dev/null "$root/etc/pacman.d/hooks/dbus-reload.hook"

    if booted; then
        systemd-tmpfiles --create "$root/etc/tmpfiles.d/memory.conf" || _log_warn "Failed to turn zswap off."
        sysctl --quiet --load "$root/etc/sysctl.d/99-zram.conf" "$root/etc/sysctl.d/99-hardening.conf" || _log_warn "Failed to apply sysctls."
        systemctl restart systemd-journald || _log_warn "Failed to restart journald."
        systemctl daemon-reload 2>/dev/null || true
    fi
    ((has_nvidia == 0)) || systemctl enable suspend-settle.service || _log_warn "Failed to enable suspend-settle."
    systemctl enable reflector.timer || _log_warn "Failed to enable reflector.timer."
    ((has_amd == 0)) || usermod -aG video "$user" || _log_warn "Failed to add $user to video group."
    usermod -aG systemd-journal "$user" || _log_warn "Failed to add $user to systemd-journal group."
    install -d -m 755 "$root/var/lib/wifi-certs"
    install -d -o "$user" -g "$(id -gn "$user")" -m 700 "$root/var/lib/wifi-certs/$user"
    if booted; then
        udevadm control --reload-rules 2>/dev/null || true
        systemctl start systemd-zram-setup@zram0.service 2>/dev/null || _log_warn "zram starts on the next boot."
    fi
}

picked() { home/.local/libexec/hal/apply-apps --packages | awk -v source="$1" '$1 == source { print $2 }'; }

enable_user_unit() {
    local -a flag=()
    [[ "$1" == *.timer || "$1" == *.path ]] && flag=(--now)
    systemctl --user enable "${flag[@]}" "$1" 2>/dev/null || _log_warn "Failed to enable $1."
}

hf_fetch() {
    local repo="$1" rev="$2" dest="$3" warn="$4" f
    shift 4
    mkdir -p "$dest"
    for f in "$@"; do
        [ -s "$dest/$f" ] && continue
        if curl -fL --retry 2 -o "$dest/$f.part" "https://huggingface.co/$repo/resolve/$rev/$f"; then
            mv "$dest/$f.part" "$dest/$f"
        else
            rm -f "$dest/$f.part"
            _log_warn "Could not download $f - $warn"
            return 1
        fi
    done
}

pkgbuild_already_installed() {
    local name="$1"
    pacman -Q "$name" &>/dev/null && return 0
    case "$name" in
    shellcheck-bin) command -v shellcheck &>/dev/null ;;
    *) return 1 ;;
    esac
}

setup_pkgbuilds() {
    _log_info "Building packages from their makers' releases..."
    local -a offered=() chosen=()
    local name
    mapfile -t offered < <(home/.local/libexec/hal/apply-apps --offered | awk '$1 == "pkgbuild" { print $2 }')
    mapfile -t chosen < <(picked pkgbuild)
    while IFS= read -r name; do
        pkgbuild_already_installed "$name" && continue
        [[ " ${offered[*]} " == *" $name "* && " ${chosen[*]} " != *" $name "* ]] && continue
        pkgbuild_install "$name" "$(pkgbuild_latest "$name" 2>/dev/null || true)" || _log_warn "Could not build $name."
    done < <(pkgbuild_names)

    if grep -qx 'term = "agy"' "${XDG_CONFIG_HOME:-$HOME/.config}/apps/apps.toml" 2>/dev/null && ! command -v agy &>/dev/null; then
        _log_info "Installing the Antigravity CLI..."
        curl -fsSL https://antigravity.google/cli/install.sh | bash || _log_warn "Could not install the Antigravity CLI."
    fi
}

setup_dotfiles() {
    [ "$DOTFILES" -eq 1 ] || return 0
    if [ ! -d ~/.files ]; then
        _log_info "Cloning .files (the terminal configs)..."
        GIT_TERMINAL_PROMPT=0 git clone https://github.com/loureq177/.files.git ~/.files || _log_warn "Could not clone .files."
    fi
    if [ -f ~/.files/install.sh ]; then
        _log_info "Installing .files..."
        bash ~/.files/install.sh || _log_warn ".files did not install: the terminal keeps its defaults."
    fi
}

setup_links() {
    local cfg_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
    _log_info "Linking home/ into ~..."
    hal_restow_home "$PWD" 1 || exit 1

    if [[ -e "$PWD/.git" && ! -L "$PWD/.git/objects" && -d "$PWD/.githooks" ]]; then
        git config --get core.hooksPath >/dev/null 2>&1 ||
            git config core.hooksPath .githooks 2>/dev/null || true
    fi

    if [ ! -e "$cfg_dir/ghostty/config" ]; then
        mkdir -p "$cfg_dir/ghostty"
        printf 'config-file = arch.conf\n' >"$cfg_dir/ghostty/config"
    fi

    _log_info "Rendering the browser and the apps..."
    "$HOME/.local/libexec/hal/apply-apps" --no-reload || _log_warn "Failed to render ~/.config/apps/apps.toml."
    _log_info "Applying UI styles..."
    "$HOME/.local/libexec/hal/apply-ui" --no-reload || _log_warn "Failed to apply UI styles."
}

setup_dictation() {
    local data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
    local dictation_venv="$data_home/hal/dictation-venv"
    local dictation_dir="$data_home/hal/dictation"
    local tier model_repo model_rev model_file
    _log_info "Installing dictation (transcribe-cpp and Cohere Transcribe 2)..."
    if ! (uv venv --allow-existing --managed-python --python 3.14 "$dictation_venv" &&
        uv pip install --python "$dictation_venv/bin/python" \
            'transcribe-cpp==0.6.0' 'numpy==2.4.4' 'onnxruntime==1.31.1'); then
        _log_warn "Could not install transcribe-cpp - dictation stays off."
        return 1
    fi

    tier="$("$dictation_venv/bin/python" -I home/.local/lib/dotfiles/dictation-model.py recommend-model 2>/dev/null || echo nano)"
    if [[ "$tier" == "2b" ]]; then
        model_repo="handy-computer/cohere-transcribe-2.0-gguf"
        model_rev="c5ee570b152bafdede71a08da15a10526d889209"
        model_file="cohere-transcribe-2.0-Q4_K_M.gguf"
    else
        model_repo="handy-computer/cohere-transcribe-2.0-nano-gguf"
        model_rev="e964315c3683c5c767418452ccce0819f455ac11"
        model_file="cohere-transcribe-2.0-nano-Q8_0.gguf"
    fi
    _log_info "Downloading Cohere Transcribe 2 ($tier; override with DICTATION_MODEL=2b|nano)..."
    if ! hf_fetch "$model_repo" "$model_rev" "$dictation_dir" "dictation stays off until it is there." "$model_file"; then
        return 1
    fi
    "$dictation_venv/bin/python" -I home/.local/lib/dotfiles/dictation-model.py warmup >/dev/null 2>&1 || true
    rm -rf "$data_home/parakeet"
    uv tool uninstall onnx-asr >/dev/null 2>&1 || true
    _log_ok "Dictation ready ($tier)."

    hf_fetch istupakov/silero-vad-onnx 3f6fc3744b9720716e2db68232fedb082c5d03dc \
        "$dictation_dir/silero-vad" "dictation will use fallback silence detection." silero_vad.onnx || true
}

setup_units() {
    local unit base
    systemctl --user daemon-reload 2>/dev/null || true
    while IFS= read -r unit; do
        base="$(basename "$unit")"
        [[ "$base" == *@.* || "$base" == "shell-debug.service" ]] && continue
        enable_user_unit "$base"
    done < <(grep -l '^\[Install\]' home/.config/systemd/user/*.{timer,service,socket,path} 2>/dev/null | sort)
    systemctl --user enable hypridle.service 2>/dev/null || _log_warn "Failed to enable hypridle.service."
    systemctl --user enable hyprpolkitagent.service 2>/dev/null || _log_warn "Failed to enable hyprpolkitagent.service."
    systemctl --user enable app-com.mitchellh.ghostty.service 2>/dev/null || _log_warn "Failed to enable Ghostty's service."
    powerprofilesctl configure-battery-aware --disable 2>/dev/null || true
    systemctl --user enable hyprsunset.service 2>/dev/null || _log_warn "Failed to enable hyprsunset.service."
}

setup_user() {
    [ "$(id -u)" -ne 0 ] || { _log_error "User setup runs as the login user, not as root."; exit 1; }
    setup_pkgbuilds
    setup_dotfiles
    setup_links
    setup_dictation || true
    setup_units
}

run_only() {
    [ "$(id -u)" -ne 0 ] || { _log_error "--only $ONLY runs as the login user, not as root."; exit 1; }
    case "$ONLY" in
    pkgbuilds) setup_pkgbuilds ;;
    dotfiles) DOTFILES=1; setup_dotfiles ;;
    links) setup_links ;;
    dictation) setup_dictation ;;
    units) setup_units ;;
    *) _log_error "Unknown --only step: $ONLY (expected: dictation, links, units, pkgbuilds, dotfiles)"; exit 2 ;;
    esac
}

show_plan() {
    local dim="$_C_DIM" nc="$_C_NC"
    _log_info "This installs the desktop on this machine"
    printf '\n  Will do:\n'
    printf '    · system upgrade (unless --no-upgrade), Hyprland, Quickshell and their packages\n'
    printf '    · home/ linked into ~, hal user services enabled\n'
    printf '    · /etc: tty1 session hook, zram, sysctl hardening, lock screen PAM\n'
    [ "$AUTOLOGIN" -eq 0 ] || printf '    · getty@tty1 autologin (--autologin, skipped if a display manager is enabled)\n'
    [ "$DOTFILES" -eq 0 ] || printf '    · .files: zsh, Ghostty, nvim and terminal tools (--dotfiles)\n'
    printf '\n%s  Optional / untouched by default:\n' "$dim"
    [ "$DOTFILES" -eq 1 ] || printf '    · .files (zsh, Ghostty, nvim, terminal tools): untouched — pass --dotfiles to install\n'
    [ "$AUTOLOGIN" -eq 1 ] || printf '    · getty@tty1 / display manager: untouched — pass --autologin to enable tty1 autologin\n'
    printf '    · browser and special workspaces: edit ~/.config/apps/apps.toml and run hal apps apply\n'
    printf '    · speech model for dictation (0.5–1.4 GB depending on hardware), if the download works\n%s' "$nc"
    printf '\n  Enter starts, Ctrl+C stops.'
    read -r _
}

run_all() {
    [ "${EUID:-$(id -u)}" -ne 0 ] || { _log_error "Do not run this script as root/sudo directly. It runs sudo for the system step."; exit 1; }
    [ -f /etc/arch-release ] || { _log_error "This desktop is for Arch Linux only."; exit 1; }
    if [ -t 0 ] && [ "$DEFAULTS" -eq 0 ]; then show_plan; fi
    if [ -t 0 ]; then
        sudo -v
        (while kill -0 "$$" 2>/dev/null; do sudo -n true 2>/dev/null; sleep 60; done) &
        SUDO_KEEPALIVE=$!
        trap '[[ -n "${SUDO_KEEPALIVE:-}" ]] && { pkill -P "$SUDO_KEEPALIVE" 2>/dev/null || true; kill "$SUDO_KEEPALIVE" 2>/dev/null || true; }' EXIT
    fi

    command -v python3 &>/dev/null || sudo pacman -S --noconfirm --needed python
    if [ "$DEFAULTS" -eq 1 ] || [ ! -f "${XDG_CONFIG_HOME:-$HOME/.config}/apps/apps.toml" ]; then
        home/.local/libexec/hal/apply-apps --defaults --no-reload
    fi

    local -a sys_args=(--system --account "$USER") picked_pkgs=()
    [ "$NO_UPGRADE" -eq 0 ] || sys_args+=(--no-upgrade)
    [ "$AUTOLOGIN" -eq 0 ] || sys_args+=(--autologin)
    mapfile -t picked_pkgs < <(home/.local/libexec/hal/apply-apps --packages | awk '$1 == "pacman" { print $2 }')
    sudo env XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}" ./install.sh "${sys_args[@]}" "${picked_pkgs[@]}"

    setup_user
    _log_ok "Desktop installed. Pick Hyprland at login, or log in on tty1."
}

main() {
    parse_args "$@"
    case "$MODE" in
    system) setup_system ;;
    user) setup_user ;;
    only) run_only ;;
    all) run_all ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
