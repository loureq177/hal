# `hal` Design Decisions

Intentional UX and architectural choices in `hal`. Read this file before auditing, refactoring, or proposing changes so settled trade-offs are not re-litigated.

## Workspaces & Navigation

- **Dynamic compacting workspaces**: Closing the last window on a workspace compacts the monitor's row. Keep physical monitor ordering and avoid auto-spreading windows across screens on monitor hotplug, while preserving dynamic compaction.
- **`SUPER+H/L` workspace stepping and edge overshoot**: Horizontal navigation steps across workspaces on the current monitor and spawns a fresh empty workspace when overshooting past a non-empty outer edge.
- **Fast touchpad workspace swipe (`workspace_swipe_cancel_ratio = 0.02`)**: Keep the low swipe cancel threshold for instant trackpad switching.

## Shell UI & Controls

- **Clean alphabetical Apps launcher on empty query**: Keep the empty-query Apps grid strictly alphabetical without inserting a frequent/recent row that shifts positions on open.
- **Headerless `SoundSubView`**: Keep `SoundSubView` without a dedicated top back-button row for visual cleanliness; direct-opened subviews close on a single `Escape`.
- **Lively animated bar sound pill**: Keep the live audio visualization on the top bar animated while keeping GPU overhead reasonable.
- **Inline drag-and-drop quick-action editor**: Keep inline drag-and-drop reordering in `ActionsDrawer.qml` rather than moving quick-action customization out of the drawer.
- **Webcam overlay in screen recording**: Keep `webcam-overlay.py` and simplify its UX (fix overlay wait hangs and add external/phone `/dev/video*` camera selection).

## Session, Tooling & Agent Surfaces

- **Single lock screen (no secondary fallback locker)**: Rely on Quickshell's `WlSessionLock` without installing `hyprlock`; harden `lock-screen` to ensure `quickshell.service` is running and retry IPC briefly before suspending.
- **Keep `hal sandbox` with native Wayland peek**: Keep the multi-session headless Hyprland/Quickshell sandbox with native GPU-accelerated interactive `PEEK-<id>` outputs on `special:sandbox` for agent UI verification.
- **CLI-first automation (drop `mcp_server.py` and `hal hook` in Phase 1)**: Real agent usage was 99.2% CLI vs 0.8% MCP across 398 sessions. Natural-English `hal` CLI with `--json` is the single automation surface (see [docs/STANDARDS.md](./STANDARDS.md)).
