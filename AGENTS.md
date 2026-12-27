# `hal` Agent Guide

Update [docs/ARCHITECTURE.md](./docs/ARCHITECTURE.md) when changing module boundaries, IPC seams (`HalIpc.qml` / `qs_hal`), or subsystems (also holds the 3-repo map).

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

- Run `./tests/run` before pushing (it also enables `.githooks/` via `core.hooksPath` on fresh clones/worktrees; `install/user.sh` does the same, or run `git config core.hooksPath .githooks`), then verify live by using the new code and trying to break it. Keep PR titles at most 65 chars so GitHub's squash-merge ` (#NNN)` suffix stays within `.githooks/commit-msg`'s 72-char limit.
- **Standard agent live UI workflow (`hal sandbox`)**: run live UI tests inside an isolated headless Hyprland + Quickshell session so the user's live desktop stays undisturbed and testing works even while the host desktop is locked:
  - `hal sandbox start --repo <repo>` (or `./home/.local/bin/hal sandbox start`)
  - `hal sandbox exec hal panel open actions` / `hal sandbox exec hal health --json`
  - `hal sandbox capture /tmp/shot.png` (inspect pixels locally in chat; never upload live desktop captures from `grim`, `hal_capture`, or `gpu-screen-recorder` to public PRs, issues, or gists)
  - `hal sandbox stop` when finished (cleans up all sandbox processes and closes any host peek window)
  - While the sandbox runs, a bot icon appears in the host top bar; clicking it or pressing `SUPER + SHIFT + Z` (`hal sandbox peek`) toggles a read-only live preview on `special:sandbox`.
- For host-only integration tests that cannot run inside the sandbox (e.g., physical multi-monitor hotplug or systemd units), run live (`qs -p <repo>/home/.config/quickshell/shell.qml` with `quickshell.service` stopped), capture with `grim`, inspect pixels locally in chat, and restart `quickshell.service`.
- In PR live-test instructions for contributors: always start with `gh pr checkout <PR>`. Standalone CLI changes can run `./home/.local/bin/hal <cmd>` or `./home/.local/libexec/hal/<cmd>` directly; anything invoked by Quickshell, Hyprland, or systemd must temporarily swap stow from the contributor's live install (`LIVE=$(realpath "$(dirname "$(readlink -f ~/.local/bin/hal)")/../../..")`, `[ "$LIVE" != "$PWD" ] && stow -D -t ~ -d "$LIVE" home && stow -R -t ~ home`, `hal reload all`).
