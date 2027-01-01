# `hal` Golden Standards

Baseline contract for `hal`. Every feature, PR, refactor, and agent session is evaluated against this document. Read alongside [docs/DECISIONS.md](./DECISIONS.md) before changing behavior.

## Product Promise

The fastest, cleanest, most predictable Hyprland desktop shell: instant interaction (<20 ms), equal power across keyboard, mouse, voice dictation, and natural-English CLI, zero bloat, and safe to try without mutating a user's machine.

## Non-Negotiable Standards

1. **Deletion-First Scope (Feature Bar)**
   A new feature, daemon, package, or setting enters `hal` only when it passes all three checks:
   - Strengthens the desktop shell core (navigation, focus, system control, input, polish) instead of duplicating a standalone app.
   - Works cleanly via keyboard, mouse, and one obvious CLI command.
   - Adds no heavy install weight, background polling daemon, or rarely used setting.
   Mediocre or unused features are deleted instead of polished.

2. **Sub-20 ms Responsiveness & Silent Idle**
   - Input-to-feedback latency **<20 ms**; animations stay inside `tests/baselines.json` frame budgets (`eDP <= 10 ms`, `DP <= 18 ms` p95).
   - **~0% CPU in idle** (event-driven, zero polling timers).
   - Animations are interruptible mid-flight and never block input; never spawn subprocesses from keystroke handlers.

3. **One Action Engine, Three Idiomatic Fronts**
   One shared state and action layer underneath; keyboard (full pointer-free use, stable hotkeys, `Esc` always steps back one layer), mouse (direct manipulation), and CLI control the exact same live state.

4. **Natural-English CLI (Zero Abbreviations, Zero Duplicates)**
   The CLI reads like telling the computer what you want, usable by humans and agents without reading `--help`:
   - **Full English words everywhere**: never `vol`, `net`, `notif`, `bri`, `bt`, `ws`, `cb`, `ag`, `cfg`, `sys`, `cmd`, `look`, `prefs`, or single-letter aliases.
   - **Bare noun reads, argument mutates**: `hal volume`, `hal theme`, `hal notifications`, `hal window`, `hal network` return current state/list without guessing `status` vs `list`; passing a value mutates (`hal volume +5`, `hal theme catppuccin`, `hal notifications clear`).
   - **Frequent everyday actions stay flat at top level**: `update`, `reload`, `cleanup`, `health`, `state`, `lock`, `screenshot`, `record`, `ocr`, `dictation`, `focus`, `timer`, `nightlight`, `awake`.
   - **One canonical command per capability** (target surface, down from 55 overlapping names):
     - *System*: `state`, `health`, `reload`, `update`, `cleanup`
     - *Audio, display & look*: `volume`, `microphone`, `media`, `brightness`, `theme`, `wallpaper`
     - *Capture & input*: `screenshot`, `record`, `ocr`, `dictation`
     - *Focus & session*: `focus`, `timer`, `nightlight`, `awake`, `lock`, `power`
     - *Desktop & layout*: `panel`, `network`, `notifications`, `clipboard`, `window`, `workspace`, `monitor`, `settings`, `apps`, `agents`, `keys`, `weather`
     - *Developer (separate `--help` footer)*: `sandbox`, `bench`, `debug`
   - **Machine-ready by default**: consistent `--json`, idempotent verbs (`on`/`off`/`set`/`open`/`close`) alongside natural shorthands, and helpful error suggestions. No separate MCP server or per-turn agent hook daemon in core (`hal` CLI + `--json` is the single automation contract).

5. **Minimal Interactions (1 Move for Top 10)**
   The 10 daily actions (launcher, windows, volume, brightness, media, focus/DND, Wi-Fi/BT, clipboard, screenshot, power) take 1 shortcut or 1 click. Secondary controls live at most 1 level deeper — no nested forms or sprawling Settings pages.

6. **Obsessive Visual & Behavioral Craft**
   Compose strictly from `home/.config/quickshell/widgets/` and `Theme.*` / `ui.toml`. Zero layout jumps while navigating, zero clipped labels, consistent corner radii and focus states, identical polish across single-monitor, multi-monitor, mixed DPI, and hotplug.

7. **Zero-Error Runtime & Graceful Degradation**
   `hal health` must stay at **0 errors and 0 warnings**. Slow or failing I/O (Bluetooth, network, media, D-Bus) never stalls the UI thread. Invalid user config falls back cleanly with a clear error message instead of a blank screen.

8. **Fearless Setup & Clean Boundaries**
   Default `install.sh` installs only `hal` (never overwrites personal dotfiles or forces display-manager/autologin changes unless opted in), with an isolated preview path and a clean `uninstall.sh`. No backward-compatibility baggage for internal architecture or bad UX decisions; keep the small public CLI and config surface coherent.

## 3-Repo Ownership Boundary

| Repo | Owns | Explicit exclusions |
| --- | --- | --- |
| `hal` (public) | Hyprland + Quickshell shell, keyboard/mouse/voice-dictation/CLI control, `agents` status (bar + LockScreen HUD), `shell-debug` error watcher, `focus-block`, `sandbox`/`bench`, portable installer | No personal apps, no cloud storage, no Flatpak/AppImage managers, no private dotfiles, no MCP/per-turn hook server |
| `FreshArchLinux` (private) | Machine provisioning (`kexec`, UKI, `bedtime`, `local.lua`), personal apps & storage (`cloud-drive`/`rclone`, Flatpak `LocalSend`/`Gear Lever`, `appimage-sync`, personal desktop apps & custom browser PKGBUILDs) | No generic shell UI or core shell behavior |
| `.files` (private) | Personal terminal/editor dev env (`zsh`, `nvim`, `yazi`, Ghostty base, Git, agent configs) | Never installed by default by `hal`'s `install.sh` |

## Transition Roadmap (Feature Freeze Until Complete)

- **Phase 0 (Baseline & Guardrails)**: Lock `docs/STANDARDS.md`, enforce Standard Gate in `AGENTS.md`, make `tests/gate` fast by default (`--live` opt-in), and add mechanical ratchets in `tests/baselines.json` + `tests/pr-guard`.
- **Phase 1 (Zero Bugs + Surface Cut)**: Fix open core bugs/UX regressions; ship the natural-English CLI (removing `now`, `mcp_server.py`, `hal hook`, abbreviations, and duplicates); move personal apps/storage (`cloud-drive`, `flatpak.txt`, `appimage-sync`, non-shell `packages.txt` apps) to `FreshArchLinux`; trim Settings and ratchet `tests/baselines.json` downward.
- **Phase 2 (Latency <20 ms + Craft)**: Measure and ratchet open/idle/wake latency, eliminate idle polling, wire `agents` status into LockScreen HUD, polish every view for multi-monitor/focus/layout consistency, and split god-files only where size hurts speed or reliability.
- **Phase 3 (60-Second Try & Release)**: Make `install.sh` non-invasive by default (opt-in `.files` and autologin), streamline isolated preview + `uninstall.sh`, and overhaul `README.md` with focused demo clips for v0.4.
