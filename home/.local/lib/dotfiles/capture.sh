# shellcheck shell=bash
# Shared helpers for screenshot, record-screen, ocr, and dictation. Source, don't execute.

SLURP_ARGS=()
_ui_sh="${XDG_CONFIG_HOME:-$HOME/.config}/ui/ui.sh"
# shellcheck disable=SC1090
[[ -r "$_ui_sh" ]] && source "$_ui_sh"  # SLURP_ARGS
unset _ui_sh

# In the background: canberra-gtk-play lasts as long as the sound, and the
# notification should not wait for it. Off the lock, which it would hold.
play_sound() { canberra-gtk-play -i "$1" >/dev/null 2>&1 200>&- & disown; }

# Allow one instance per lock name; the lock lives on fd 200 until `exec 200>&-`.
single_instance() {
    exec 200>"${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/$1.lock"
    flock -n 200 || exit 0
}

HYPRPICKER_PID=""
_PICK_TMP=""
_kill_picker() {
    if [[ -n "$HYPRPICKER_PID" ]]; then
        kill "$HYPRPICKER_PID" 2>/dev/null || true
        wait "$HYPRPICKER_PID" 2>/dev/null || true
        HYPRPICKER_PID=""
    fi
}

stop_picker() {
    _kill_picker
    [[ -z "$_PICK_TMP" ]] || rm -f -- "$_PICK_TMP" "$_PICK_TMP.moved"
    _PICK_TMP=""
}

# Freeze the screen with hyprpicker and wait until its layer surface maps on
# every output so slurp opens on top of the frozen frame.
_start_picker() {
    local layers state i
    hyprpicker -r -z >/dev/null 2>&1 200>&- &
    HYPRPICKER_PID=$!

    if ! command -v hyprctl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        sleep 0.2
        kill -0 "$HYPRPICKER_PID" 2>/dev/null || HYPRPICKER_PID=""
        return 0
    fi

    for ((i = 0; i < 30; i++)); do
        if ! kill -0 "$HYPRPICKER_PID" 2>/dev/null; then
            HYPRPICKER_PID=""
            return 0
        fi
        layers=$(timeout 1 hyprctl layers -j 2>/dev/null) || layers=""
        state=$(jq -r '
            if type != "object" or length == 0 then "fallback"
            elif [.[] | any(.levels[]?[]?; .namespace == "hyprpicker")] | all then "ready"
            else "wait"
            end
        ' <<<"$layers" 2>/dev/null) || state="fallback"
        case "$state" in
        ready) return 0 ;;
        wait) sleep 0.03 ;;
        *)
            sleep 0.2
            kill -0 "$HYPRPICKER_PID" 2>/dev/null || HYPRPICKER_PID=""
            return 0
            ;;
        esac
    done
    kill -0 "$HYPRPICKER_PID" 2>/dev/null || HYPRPICKER_PID=""
}

# Visible windows as slurp rects, skipping those hidden behind a fullscreen one.
# Optional $1: pre-fetched `hyprctl monitors -j` JSON.
window_rects() {
    local mons="${1:-$(timeout 5 hyprctl monitors -j 2>/dev/null || echo "[]")}"
    jq -r --argjson mons "$mons" '
      [ $mons[]? | (if .specialWorkspace.name != "" then .specialWorkspace.name else .activeWorkspace.name end) ] as $ws |
      [ .[]? | select(.fullscreen != 0) | .workspace.name ] as $fs_ws |
      .[]? | select(
        .mapped and (.hidden | not) and
        (.workspace.name as $w | $ws | index($w)) and
        ((.workspace.name as $w | $fs_ws | index($w) | not) or .fullscreen != 0 or .floating)
      ) |
      "\(.at[0]),\(.at[1]) \(.size[0])x\(.size[1])"
    ' <<<"$(timeout 5 hyprctl clients -j 2>/dev/null || echo "[]")" 2>/dev/null || true
}

# Every monitor as a slurp rect, in logical pixels as slurp counts them.
output_rects() {
    local mons="${1:-$(timeout 5 hyprctl monitors -j 2>/dev/null || echo "[]")}"
    jq -r '
      .[]? | (if .transform % 2 == 1 then [.height, .width] else [.width, .height] end) as $s |
      "\(.x),\(.y) \($s[0] / .scale | floor)x\($s[1] / .scale | floor)"
    ' <<<"$mons" 2>/dev/null || true
}

# What moves the windows while slurp is up: a workspace or special shown, a window
# opened, closed, moved, floated or made fullscreen (Hyprland's socket2 events).
_LAYOUT_EVENTS='^(workspace|activespecial|openwindow|closewindow|movewindow|changefloatingmode|fullscreen)>>'

# _restart_on_layout PID FLAG: kills slurp's PID at the first of them, FLAG made first.
_restart_on_layout() {
    local sock="${XDG_RUNTIME_DIR:-}/hypr/${HYPRLAND_INSTANCE_SIGNATURE:-}/.socket2.sock" line
    [[ -S "$sock" ]] || return 0
    exec < <(exec socat -u "UNIX-CONNECT:$sock" - 2>/dev/null)
    while IFS= read -r line; do
        [[ "$line" =~ $_LAYOUT_EVENTS ]] || continue
        : >"$2"
        kill "$1" 2>/dev/null
        break
    done
    kill $! 2>/dev/null
}

# pick_region [--freeze] [--windows] [--outputs]: an area from slurp into $GEOM;
# returns 1 when cancelled. With --freeze, leaves hyprpicker running on success so
# callers capture the frozen frame (call stop_picker after grim). slurp starts again,
# with the windows where they are now, when they move under it.
# shellcheck disable=SC2034  # GEOM is read by the sourcing script
pick_region() {
    local arg freeze=false windows=false outputs=false rects mons out slurp watch="" rc
    for arg in "$@"; do
        case "$arg" in
        --freeze) freeze=true ;;
        --windows) windows=true ;;
        --outputs) outputs=true ;;
        esac
    done
    out=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/pick_region.XXXXXX")
    _PICK_TMP="$out"
    while :; do
        rects=""
        if $windows || $outputs; then
            mons=$(timeout 5 hyprctl monitors -j 2>/dev/null || echo "[]")
            ! $windows || rects+="$(window_rects "$mons")"$'\n'
            ! $outputs || rects+="$(output_rects "$mons")"$'\n'
        fi
        rects="$(sed '/^$/d' <<<"$rects")"
        if $freeze; then
            _start_picker
        fi
        if [[ -n "$rects" ]]; then
            slurp "${SLURP_ARGS[@]}" <<<"$rects" >"$out" 200>&- &
        else
            slurp "${SLURP_ARGS[@]}" >"$out" 200>&- &
        fi
        slurp=$!
        if $windows; then
            _restart_on_layout "$slurp" "$out.moved" 200>&- &
            watch=$!
        fi
        rc=0
        wait "$slurp" || rc=$?
        if [[ -n "$watch" ]]; then
            pkill -P "$watch" 2>/dev/null || true
            kill "$watch" 2>/dev/null || true
            wait "$watch" 2>/dev/null || true
            watch=""
        fi
        if [[ -e "$out.moved" ]]; then
            rm -f -- "$out.moved"
            # A slurp done just before the kill keeps its pick.
            if ((rc == 143)); then
                _kill_picker
                # The frozen frame waits for the workspace's slide (look.lua) to end.
                ! $freeze || sleep 0.45
                continue
            fi
        fi
        break
    done
    GEOM=$(<"$out")
    rm -f -- "$out" "$out.moved"
    _PICK_TMP=""
    if ((rc != 0)); then
        _kill_picker
        return 1
    fi
    return 0
}

is_click() { [[ -z "$1" || "$1" =~ [[:space:]]1x1$ ]]; }

# A muted microphone is unmuted while recording/dictating, muted again after.
mic_unmute() {
    if wpctl get-volume @DEFAULT_AUDIO_SOURCE@ 2>/dev/null | grep -q MUTED; then
        wpctl set-mute @DEFAULT_AUDIO_SOURCE@ 0 200>&- && : >"$1"
    fi
}

mic_restore() {
    if [[ -f "$1" ]]; then
        wpctl set-mute @DEFAULT_AUDIO_SOURCE@ 1 200>&- || true
        rm -f "$1"
    fi
}

focused_output() {
    timeout 5 hyprctl monitors -j 2>/dev/null | jq -r '.[] | select(.focused) | .name' 2>/dev/null || true
}

# True while PID exists and has not exited into zombie state (kill -0 succeeds on zombies).
_pid_alive() {
    kill -0 "$1" 2>/dev/null || return 1
    local stat=""
    read -r stat <"/proc/$1/stat" 2>/dev/null || return 1
    [[ "${stat##*) }" != Z* ]]
}

# Stop the PID stored in FILE (optional signal, default TERM; optional 20ms poll count).
stop_pid_file() {
    local file=$1 sig=${2:-TERM} polls=${3:-0} pid="" n
    [[ -f "$file" ]] || return 0
    read -r pid <"$file" 2>/dev/null || true
    if [[ -n "$pid" ]] && _pid_alive "$pid"; then
        kill -s "$sig" "$pid" 2>/dev/null || true
        n=$polls
        while ((n-- > 0)) && _pid_alive "$pid"; do sleep 0.02; done
        if ((polls > 0)) && _pid_alive "$pid"; then
            kill -s TERM "$pid" 2>/dev/null || true
            n=25
            while ((n-- > 0)) && _pid_alive "$pid"; do sleep 0.02; done
            _pid_alive "$pid" && kill -s KILL "$pid" 2>/dev/null || true
        fi
    fi
    rm -f "$file"
}

# Unique D-Bus connection owning org.freedesktop.Notifications; changes whenever
# Quickshell restarts and resets notification IDs to 1.
_notif_server_owner() {
    command -v gdbus >/dev/null 2>&1 || return 0
    local out
    out=$(timeout 1 gdbus call --session \
        --dest org.freedesktop.DBus \
        --object-path /org/freedesktop/DBus \
        --method org.freedesktop.DBus.GetNameOwner \
        org.freedesktop.Notifications 2>/dev/null) || return 0
    [[ "$out" =~ \'([^\']+)\' ]] && printf '%s\n' "${BASH_REMATCH[1]}"
}

# Run `notify-send -A ...` while guarding against notification ID reuse after a
# Quickshell restart: prune waiters from previous D-Bus owners and drop any action
# returned after the notification daemon's unique owner changed.
notify_action() {
    local owner_before owner_after dir file old_owner old_pid action
    owner_before=$(_notif_server_owner || true)
    dir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/hal-notify-waiters"
    if [[ -n "$owner_before" ]]; then
        mkdir -p "$dir" 2>/dev/null || true
        for file in "$dir"/*; do
            [[ -f "$file" ]] || continue
            old_pid="${file##*/}"
            read -r old_owner <"$file" 2>/dev/null || old_owner=""
            if ! kill -0 "$old_pid" 2>/dev/null; then
                rm -f "$file"
            elif [[ -n "$old_owner" && "$old_owner" != "$owner_before" ]]; then
                pkill -P "$old_pid" 2>/dev/null || true
                kill "$old_pid" 2>/dev/null || true
                rm -f "$file"
            fi
        done
        printf '%s\n' "$owner_before" >"$dir/$$" 2>/dev/null || true
    fi
    action=$(notify-send "$@" 2>/dev/null || true)
    [[ -z "$owner_before" ]] || rm -f "$dir/$$" 2>/dev/null || true
    if [[ -n "$owner_before" ]]; then
        owner_after=$(_notif_server_owner || true)
        if [[ -n "$owner_after" && "$owner_after" != "$owner_before" ]]; then
            return 0
        fi
    fi
    printf '%s' "$action"
}
