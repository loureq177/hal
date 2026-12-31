# `hal` Agent Guide

Update [docs/ARCHITECTURE.md](./docs/ARCHITECTURE.md) when changing module boundaries, IPC seams (`HalIpc.qml` / `qs_hal`), or subsystems (also holds the 3-repo map). Read [docs/DECISIONS.md](./docs/DECISIONS.md) before auditing or refactoring so intentional UX and architecture choices are preserved.

## Repo & Sources of Truth

- Live shell is stowed from `~/.local/share/hal/home`; develop in `~/Projects/hal` (never edit `~/.local/share/hal` directly).
- Keep `hal` hardware-portable: gate machine-specific behavior on runtime detection so it no-ops elsewhere.
- Edit `home/.config/ui/` (`hal apply-ui --no-reload`) and `home/.config/apps/catalog.toml` (`hal apply-apps`), never rendered outputs.

## Shell UX

- **Keyboard-first**: every control works without a pointer; align single-letter hotkeys with visible labels and check against `H/J/K/L`, `O`, sliders, and header chips.
- **Direct manipulation**: edit inline rather than via modal forms.
- **Visual restraint**: compose from `home/.config/quickshell/widgets/` and `Theme.*`.

## Runtime Gotchas

- **QML**: sync editable `TextInput`/`TextEdit` text imperatively so typing preserves bindings; use `CommandRunner` instead of mutating a running `Process`.
- **Hyprland Lua**: guard nullable/expired userdata (`ws`, `ws.id`, `ws.monitor`, `win`, `win.workspace`, `type(win.at) == "table"`, `get_cursor_pos`, `get_monitor_*`), close `io.open`/`io.popen` handles, and bound recursive `hl.dispatch`.

## Verify

- Run `./tests/run --changed` for fast (~1 s) incremental lint while editing, and `./tests/gate` before opening a PR (runs `--changed`, full `./tests/run`, `hal sandbox smoke` when QML/Hyprland changes, and `tests/pr-guard` against `tests/baselines.json` LOC/holdout limits). Use `hal bench-anim` to measure live monitor animation frame pacing (`eDP-2` / `DP-2`) when touching animations or blur. Never mock internal `hal` scripts (`apply-ui`, `apply-apps`, `hal`, `HalIpc`) in new tests when real execution in a temp `HOME` is possible — mocked boundaries hide flag/JSON-key drift. Never swallow internal tool errors with `stderr=DEVNULL` + `check=False`.
- After `./tests/run`, verify live by exercising the real code path and trying to break it; confirm `hal health` reports **zero errors and zero warnings** (never leave warnings in the bar). For interactive UI or launcher changes, record a short local video of rapid typing/navigation (`gpu-screen-recorder`) and inspect frames — static screenshots miss stutter; never spawn subprocesses (`Settings.refresh()`, `CommandRunner`) from keystroke handlers. Keep PR titles at most 65 chars so GitHub's squash-merge ` (#NNN)` suffix stays within `.githooks/commit-msg`'s 72-char limit.
- **Standard agent live UI workflow (`hal sandbox`)**: run live UI tests inside an isolated headless Hyprland + Quickshell session so the user's live desktop stays undisturbed and testing works even while the host desktop is locked:
  - `hal sandbox smoke --repo <repo>` (one-shot headless panel, notification-action, and zero-warning health tour)
  - `hal sandbox start --repo <repo>` (or `./home/.local/bin/hal sandbox start`)
  - `hal sandbox exec hal panel open actions` / `hal sandbox exec hal health --json`
  - `hal sandbox capture /tmp/shot.png` (isolated dummy-data sandbox captures and recordings are safe to attach to public PRs and show in chat; never upload live host desktop captures from `grim`, `hal_capture`, or host `gpu-screen-recorder` to public PRs, issues, or gists)
  - `hal sandbox stop` when finished (cleans up all sandbox processes and closes any host peek window)
  - While the sandbox runs, a bot icon appears in the host top bar; clicking it or pressing `SUPER + SHIFT + A` (`hal sandbox peek`) toggles a read-only live preview on `special:sandbox`.
- For host-only integration tests that cannot run inside the sandbox (e.g., physical multi-monitor hotplug or systemd units), run live (`qs -p <repo>/home/.config/quickshell/shell.qml` with `quickshell.service` stopped), capture with `grim`, inspect pixels locally in chat, and restart `quickshell.service`.
- In PR live-test instructions for contributors: make commands work from any directory regardless of where the repo is cloned by resolving it first and chaining with `&&`: `{ [ -f home/.local/bin/hal ] || cd "$(realpath "$(dirname "$(readlink -f "$(command -v hal)")")/../../..")"; } && gh pr checkout <PR>`. Standalone CLI changes can run `./home/.local/bin/hal <cmd>` or `./home/.local/libexec/hal/<cmd>` directly; anything invoked by Quickshell, Hyprland, or systemd must swap/restow via the shared helper (`source home/.local/lib/dotfiles/hal-update.sh && LIVE=$(hal_find_repo) && hal_swap_home "$PWD" && hal reload all && hal health`) and swap back afterwards (`hal_swap_home "$LIVE" && hal reload all && hal health`). Never run bare `stow -D && stow -R` (running it outside the repo or mid-watch unlinks `hyprland.lua` and trips Hyprland Emergency mode; prefer `hal sandbox` above / `HAL-208` for isolated UI testing).
