# `hal` Architecture

A 1-page map of `hal`'s subsystems, IPC seams, and source-of-truth files. Update this file whenever module boundaries or contracts change.

## 3-Repo Boundary

| Repo | Visibility | Owns |
| --- | --- | --- |
| `hal` | Public | Standalone Arch shell: Hyprland Lua config, Quickshell UI, `hal` CLI & agent skill, user scripts/units, portable installer & `/etc` |
| `.files` | Private | Cross-machine dev env (`zsh`, `nvim`, `yazi`, Ghostty base config, Git config, agent configs) |
| `FreshArchLinux` | Private | Machine-specific Legion S7 boot/hardware provisioner (`kexec`, UKI, `bedtime`, `legion-backlight`, `hypr/local.lua`) |

## Subsystems

### 1. Compositor (`home/.config/hypr/`)
- `hyprland.lua`: entry point; loads `ui.lua`, `apps.lua`, `settings.lua`, `displays.lua`, and optional machine-local `local.lua`.
- `hyprland/look.lua`: animations, gaps, borders, window/layer rules, lone-window (`fill_single`) rules.
- `hyprland/binds.lua`: keyboard/mouse binds; routes shell actions through `hl.dsp.global("shell:<name>")` and Lua helpers.
- `hyprland/workspaces.lua`: public facade and live Hyprland event/lid/drag-edge wiring composing:
  - `hyprland/monitor_layout.lua`: pure 2D monitor rectangle geometry, saved-layout validation, deterministic packing, and neighbor lookup.
  - `hyprland/monitors.lua`: monitor rules, clamshell panel parking/unparking, DPMS wake, `forget`, and graceful `disable`.
  - `hyprland/workspace_row.lua`: physical-order workspace rows, ID allocation, compaction, ownership snapshots, reconnect restore, and orphan adoption.
  - `hyprland/navigation.lua`: 2D directional `focus`/`throw`, `step`, `focus_nth`/`send_nth`, floating clamp/toggle, and drag-edge `carry`.
- `hyprland/quickapps.lua`: Quick Apps special workspace show/hide/toggle and window-routing rules.
- `hyprland/util.lua`: shared helpers (`set_bar_position`, `focus_dim`, cursor/monitor queries).

### 2. Shell UI (`home/.config/quickshell/`)
- `shell.qml`: root loader assembling views and singletons.
- **State singletons**: `Theme.qml`, `Prefs.qml`, `Panels.qml`, `Hypr.qml`, `Audio.qml`, `Battery.qml`, `Brightness.qml`, `Modes.qml`, `Notifications.qml`, `Settings.qml`, `Commands.qml` (aligned with `hal` CLI subcommands for launcher `/` execution), `Keybinds.qml`, `System.qml`, `Weather.qml`.
- **IPC seam**: `HalIpc.qml` (`IpcHandler { target: "hal" }`) is the single JSON RPC surface between external callers (`hal`) and Quickshell state/actions.
- **Primitives**: `widgets/` (`CommandRunner`, `JsonStore`, `Drawer`, `OverlayPanel`, `PillBar`, `Scrollable`, `ScrubSlider`, `AppIcon`, `SectionDivider`, `SelectList`, `LineIcon`, `StyledText`, etc.) — views must compose from these rather than hand-rolling controls or raw `Process` mutations.
- **Views**: `views/` (`Bar`, `ActionsDrawer`, `LockScreen`, `LookView`, `NotificationCenter`, `NotificationToasts`, `Osd`, `PowerView`, `RecordOverlay`, `WeatherView`, `WhichKey`, `launcher/*`, `actionmenu/*`).

### 3. CLI & User Scripts (`home/.local/bin/`, `home/.local/lib/`, `home/.local/libexec/hal/`)
- `home/.local/bin/`: only `hal` (thin bash dispatcher) and `prime-run` (GPU launch wrapper) sit on `PATH`.
- `home/.local/lib/hal/`: modular Python CLI package (`ipc`, `agents`, `health`, `hypr`, `sandbox`, `shell`, `system`, `fmt`, `help`, `cli`).
- `home/.agents/skills/hal/SKILL.md`: global AI-agent skill for `hal` CLI discovery across projects (stowed to `~/.agents/skills/hal` and symlinked for Antigravity/OpenCode when present).
- `home/.local/libexec/hal/`: standalone tools and session helpers dispatched by `hal <cmd>` or invoked directly by Quickshell (`Commands.libexec`), Hyprland, and systemd (`apply-ui`, `apply-apps`, `screenshot`, `record-screen`, `dictation`, `ocr`, `clipboard`, `timer`, `wallpaper`, `network`, `wifi`, `default-apps`, `shell-debug`, `sysupdate`, `sysclean`, `lock-screen`, `awake-toggle`, `battery-care`, `check-updates`, `bt-agent`, `oom-notify`).
- `home/.local/lib/dotfiles/`: shared shell/Python helpers (`common.sh`, `tasks.sh`, `capture.sh`, `pkgbuilds.sh`, `hal-update.sh`, `audio-devices.py`, `audio-spectrum.py`, `dictation-model.py`, `webcam-overlay.py`).

### 4. Single Sources of Truth
| Source | Renderer | Rendered outputs |
| --- | --- | --- |
| `home/.config/ui/ui.toml` + `themes/*.toml` | `apply-ui` | Generated at install/runtime (untracked in git): `quickshell/ui.json`, `hypr/ui.lua`, `ui/ui.sh`, `gtk-{3,4}.0/gtk.css`, `qt6ct/*`, `ghostty/ui.conf`, `git/delta-ui.conf`, `nvim/after/plugin/ui.lua`, `hypr/hyprtoolkit.conf`, `btop/themes/hal.theme` |
| `home/.config/apps/catalog.toml` + `~/.config/apps/apps.toml` | `apply-apps` | `~/.config/apps/apps.lua`, `~/.config/apps/apps.json`, `~/.config/hyprland-mimeapps.list` |
| `~/.config/quickshell/prefs.json` | `Prefs.qml` | Bar/UI preferences |

### 5. Verification (`tests/`)
- `tests/run`: parallel Bats runner (`static.bats`, `consistency.bats`, `unit.bats`, `qml_runtime.bats`, `hooks.bats`) with isolated temporary `HOME`.
- `tests/qml_runtime.bats` + `tests/tools/qml_runtime_test.qml`: offscreen Quickshell (`QT_QPA_PLATFORM=offscreen`) integration suite booting all 14 singletons, `HalIpc`, core widgets, real `apply-ui`/`apply-apps`, and `hal` CLI round-trips, asserting zero runtime or teardown warnings.
- `tests/tools/qml_check.py`: `qmllint` + runtime-safety hygiene (`lint`) and Hyprland↔Quickshell↔`hal` contracts (`seam`).
