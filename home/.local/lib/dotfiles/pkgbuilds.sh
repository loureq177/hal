# shellcheck shell=bash
# ~/.local/share/pkgbuilds: packages built from their makers' releases instead of the AUR,
# this repo's and the machine layer's.

PKGBUILDS_DIR=${PKGBUILDS_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/pkgbuilds}

pkgbuild_names() {
    local f
    for f in "$PKGBUILDS_DIR"/*/PKGBUILD; do
        [[ -f "$f" ]] || continue
        f=${f%/PKGBUILD}
        printf '%s\n' "${f##*/}"
    done
}

# The newest version its maker released: the PKGBUILD's _latest.
pkgbuild_latest() {
    (cd "$PKGBUILDS_DIR/$1" && source ./PKGBUILD && _latest)
}

# Update installed pacman packages matching $PKGBUILDS_DIR; populates PKGBUILD_ROWS/UPDATED/FAILED.
pkgbuild_sync_installed() {
    local name inst inst_full inst_ver spec_ver spec_rel latest target cmp=""
    PKGBUILD_ROWS="" PKGBUILD_UPDATED=0 PKGBUILD_FAILED=0
    command -v pacman >/dev/null 2>&1 || return 0
    command -v vercmp >/dev/null 2>&1 && cmp=vercmp
    while IFS= read -r name; do
        inst=$(pacman -Q "$name" 2>/dev/null || true)
        [[ -n "$inst" ]] || continue
        inst_full=${inst#* }; inst_ver=${inst_full%-*}
        declare -F task_status >/dev/null && task_status "Checking $name"
        spec_ver="" spec_rel="1" target=""
        read -r spec_ver spec_rel < <(cd "$PKGBUILDS_DIR/$name" && source ./PKGBUILD && printf '%s %s\n' "${pkgver:-}" "${pkgrel:-1}") 2>/dev/null || true
        latest=$(pkgbuild_latest "$name" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)
        if [[ -n "$latest" ]] && { [[ -n "$cmp" ]] && (("$($cmp "$inst_ver" "$latest")" < 0)) || [[ -z "$cmp" && "$inst_ver" != "$latest" ]]; }; then
            target=$latest
        elif [[ -n "$spec_ver" ]] && { [[ -n "$cmp" ]] && (("$($cmp "$inst_full" "${spec_ver}-${spec_rel}")" < 0)) || [[ -z "$cmp" && "$inst_full" != "${spec_ver}-${spec_rel}" ]]; }; then
            target=$spec_ver
        elif [[ -z "$latest" ]]; then
            PKGBUILD_ROWS+="${PKGBUILD_ROWS:+$'\n'}${name}"$'\t'"check failed (offline?)"; PKGBUILD_FAILED=$((PKGBUILD_FAILED + 1)); continue
        fi
        [[ -n "$target" ]] || continue
        if ! sudo -n true 2>/dev/null; then
            PKGBUILD_ROWS+="${PKGBUILD_ROWS:+$'\n'}${name}"$'\t'"${inst_ver} → ${target} (needs sudo)"; PKGBUILD_FAILED=$((PKGBUILD_FAILED + 1)); continue
        fi
        declare -F task_status >/dev/null && task_status "Building $name $target"
        if pkgbuild_install "$name" "$target"; then
            PKGBUILD_ROWS+="${PKGBUILD_ROWS:+$'\n'}${name}"$'\t'"${inst_ver} → ${target}"; PKGBUILD_UPDATED=$((PKGBUILD_UPDATED + 1))
        else
            PKGBUILD_ROWS+="${PKGBUILD_ROWS:+$'\n'}${name}"$'\t'"build failed"; PKGBUILD_FAILED=$((PKGBUILD_FAILED + 1))
        fi
    done < <(pkgbuild_names)
}

# NAME [VERSION]: built in a copy and installed; another version than the PKGBUILD's
# takes its sources' sums at download.
pkgbuild_install() {
    local name=$1 version=${2:-} dir=${XDG_CACHE_HOME:-$HOME/.cache}/pkgbuilds/${1:?}
    rm -rf "$dir"
    mkdir -p "$dir"
    cp -RL "$PKGBUILDS_DIR/$name/." "$dir/" || return 1
    if [[ -n "$version" ]] && ! grep -qxF "pkgver=$version" "$dir/PKGBUILD"; then
        awk -v ver="$version" '
            /^pkgver=/ { print "pkgver=" ver; next }
            /^pkgrel=/ { print "pkgrel=1"; next }
            { print }
        ' "$dir/PKGBUILD" >"$dir/PKGBUILD.tmp" && mv -f "$dir/PKGBUILD.tmp" "$dir/PKGBUILD"
        (cd "$dir" && updpkgsums) || return 1
    fi
    (cd "$dir" && makepkg -sric --noconfirm)
}
