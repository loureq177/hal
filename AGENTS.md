# `hal` Agent Guide

## Standard Gate (Before Writing Code)

Read [docs/STANDARDS.md](./docs/STANDARDS.md) and [docs/DECISIONS.md](./docs/DECISIONS.md) before changing behavior or adding features. Update [docs/ARCHITECTURE.md](./docs/ARCHITECTURE.md) when module boundaries, IPC seams (`HalIpc.qml` / `qs_hal`), or subsystems change.

- **Challenge scope violations immediately**: stop and ask the user before implementing anything that fails the Feature Bar in `docs/STANDARDS.md`, adds an abbreviated/duplicate CLI command, introduces an idle polling timer or background daemon, or pulls personal apps/storage into `hal` (those belong in `FreshArchLinux` or `.files`).
- **Delete before adding**: prefer removing weak features, redundant wrappers, and stale config over adding compatibility shims.
- **Strict one-way baselines**: `tests/baselines.json` may only tighten, never loosen, and repo ceilings (`max_prod_loc`, `max_files_over_400_loc`, `max_cli_top_level_commands`) have no bypass. Never add `allow-*` PR labels (`allow-large-pr`, `allow-test-removal`, `allow-no-test`) without explicit user approval.
- **No unprompted meta-QA sprawl**: do not add new CI linters, typecheckers, or test harnesses unless they directly guard a specific recurring bug.

## Repo & Sources of Truth

- Live shell is stowed from `~/.local/share/hal/home`; develop in `~/Projects/hal` (never edit `~/.local/share/hal` directly).
- Keep `hal` hardware-portable: gate machine-specific behavior on runtime detection so it no-ops elsewhere.
- Edit `home/.config/ui/` (`hal apply-ui --no-reload`) and `home/.config/apps/catalog.toml` (`hal apply-apps`), never rendered outputs.

## Shell UX

- **Keyboard-first**: every control works without a pointer; align single-letter hotkeys with visible labels, keep `Esc` stepping back one layer, and check against `H/J/K/L`, `O`, sliders, and header chips.
- **Direct manipulation**: edit inline rather than via modal forms.
- **Visual restraint**: compose from `home/.config/quickshell/widgets/` and `Theme.*`.

## Runtime Gotchas

- **QML**: sync editable `TextInput`/`TextEdit` text imperatively so typing preserves bindings; use `CommandRunner` instead of mutating a running `Process`; never spawn subprocesses (`Settings.refresh()`, `CommandRunner`) from keystroke handlers.
- **Hyprland Lua**: guard nullable/expired userdata (`ws`, `ws.id`, `ws.monitor`, `win`, `win.workspace`, `type(win.at) == "table"`, `get_cursor_pos`, `get_monitor_*`), close `io.open`/`io.popen` handles, and bound recursive `hl.dispatch`.

## Fast Verification Contract

Keep verification fast and proportional — never run heavy visual/video loops for non-visual changes.

- **While editing (~0.1 s)**: run `./tests/run --changed`.
- **Before opening a PR (default fast gate)**: run `./tests/gate` (runs `--changed`, full `./tests/run` including the <3 s offscreen `qml_runtime` zero-warning boot check, and `tests/pr-guard` against `tests/baselines.json`). Subsequent `git commit` / `git push` hooks skip duplicate `tests/run` automatically when the working tree matches the stamped `hal-tested-tree`.
- **Conditional live checks (only when relevant)**:
  - `./tests/gate --live` (adds `hal sandbox smoke`) — run **only** when changing window/panel layout, keyboard navigation/focus, monitor topology, or `sandbox.py`.
  - `hal sandbox capture /tmp/shot.png` — run for visual/layout/theme PRs (isolated dummy-data sandbox captures are safe on public PRs; never upload live host captures from `grim`, `hal_capture`, or host `gpu-screen-recorder` to public PRs, issues, or gists).
  - Short local recording (`gpu-screen-recorder`) + `hal bench-anim` — run **only** when changing animations, gestures, blur, scrims, or scroll physics (never for static UI, text, or CLI/logic edits).
- **Test hygiene**: never mock internal `hal` scripts (`apply-ui`, `apply-apps`, `hal`, `HalIpc`) when real execution in a temp `HOME` is possible, and never swallow internal tool errors with `stderr=DEVNULL` + `check=False`. Keep PR titles at most 65 chars so GitHub's squash-merge ` (#NNN)` stays within `.githooks/commit-msg`'s 72-char limit.
- **Isolated sandbox commands (`hal sandbox`)**:
  - Never spawn test windows, nested Hyprland compositors, or Quickshell on the live `WAYLAND_DISPLAY` — use `hal sandbox` off-screen.
  - `hal sandbox smoke --repo <repo>` | `hal sandbox start --repo <repo>` | `hal sandbox exec <cmd>` | `hal sandbox capture /tmp/shot.png` | `hal sandbox stop`
  - While running, a bar icon or `SUPER + SHIFT + A` (`hal sandbox peek`) toggles read-only preview on `special:sandbox`.
- **Host-only checks** (physical multi-monitor hotplug or systemd units): run live (`qs -p <repo>/home/.config/quickshell/shell.qml` with `quickshell.service` stopped), confirm `hal health` reports **0 errors and 0 warnings**, and restart `quickshell.service`.
- **Contributor `Try live:` PR instructions**: resolve the repo from any directory and chain with `&&`: `{ [ -f home/.local/bin/hal ] || cd "$(realpath "$(dirname "$(readlink -f "$(command -v hal)")")/../../..")"; } && gh pr checkout <PR>`. Standalone CLI changes run `./home/.local/bin/hal <cmd>` directly; anything invoked by Quickshell, Hyprland, or systemd swaps via the helper (`source home/.local/lib/dotfiles/hal-update.sh && LIVE=$(hal_find_repo) && hal_swap_home "$PWD" && hal reload all && hal health`) and swaps back (`hal_swap_home "$LIVE" && hal reload all && hal health`). Never run bare `stow -D && stow -R`.
