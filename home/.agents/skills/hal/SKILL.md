---
name: hal
description: Controls and inspects the user's Arch Linux Hyprland + Quickshell desktop shell via the `hal` CLI (`--json` for structured output). Use in any project when you need desktop state, screenshots or OCR, clipboard, window/workspace/monitor control, volume/microphone/media/brightness, notifications, focus/timer/awake modes, themes, system health, or an isolated headless Hyprland sandbox (`hal sandbox`) for visual/GUI testing.
allowed-tools: Bash(hal:*)
---

# HAL Desktop CLI

Single natural-English CLI for the running Hyprland + Quickshell desktop. Prefer `hal --json <cmd>` when parsing output programmatically; bare nouns read state/lists and passing arguments mutates. Run `hal --help` or `hal help <command>` for exact usage.

## Commands

- **System:** `hal state`, `hal health`, `hal reload [quickshell|hyprland|all]`, `hal update [--self]`, `hal cleanup [--auto] [--all]`
- **Audio, display & appearance:** `hal volume [status|<PCT>|±N|mute|unmute|device|stream]`, `hal microphone [status|<PCT>|±N|mute|unmute|call-mute|device]`, `hal media [play|pause|toggle|next|prev|seek]`, `hal brightness [<PCT>|±N]`, `hal theme [list|<NAME>|accent|set|reset|dump|apply]`, `hal wallpaper [list|<PATH|NAME>|set|init|thumbs]`
- **Capture & input:** `hal screenshot [screen|window [SEL]|region|fullscreen] [--monitor M|--geom G|--window W|--output P|--clipboard]`, `hal record [start|stop|audio|mic|cam]`, `hal ocr [screen|window|region] [--geom G|--monitor M|--window W|--lang L|--clipboard]`, `hal dictation [status|toggle|stop|cancel]`
- **Focus & session:** `hal focus [on|off|toggle|<DUR> [GOAL]|goal <TEXT|clear>]`, `hal timer [<DUR> [NAME]|stop]`, `hal nightlight [on|off|toggle|kelvin|schedule]`, `hal awake [on|off|toggle]`, `hal battery [status|care [on|off|toggle]]`, `hal lock`, `hal power [status|cancel|lock|suspend|logout|reboot|poweroff]`
- **Desktop & layout:** `hal panel [open|close|toggle|back] [NAME] [MODE]`, `hal network [wifi|bluetooth|dns|tailscale|vpn]`, `hal notifications [list|dismiss|dismiss-app|activate|invoke|clear]`, `hal clipboard [list|get|copy|wipe]`, `hal window [...]`, `hal workspace [...]`, `hal monitor [...]`, `hal settings [list|get|set|reset]`, `hal apps [list|launch|defaults|default|apply]`, `hal agents [status|set|remove|clear]`, `hal keys [FILTER]`, `hal weather [status|refresh]`
- **Developer:** `hal sandbox <start|stop|status|list|exec|capture|peek|smoke> [--id NAME]`, `hal bench`, `hal debug [status|on|off|log|scan|clear]`, `hal run [--who NAME] [--why REASON] -- <CMD...>`

## Isolated GUI Testing (`hal sandbox`)

Never spawn test windows, nested compositors, or Quickshell instances on the user's live `WAYLAND_DISPLAY`. Use `hal sandbox` to test GUI or desktop changes off-screen (pass `--id <name>` or `--id auto` for parallel sessions):

```sh
hal sandbox start --id myproj --no-peek   # isolated headless Hyprland + Quickshell
hal sandbox exec --id myproj <cmd...>     # run any app or hal command inside the sandbox
hal sandbox capture --id myproj /tmp/shot.png
hal sandbox peek --id myproj              # native full-FPS interactive Wayland peek on special:sandbox
hal sandbox stop --id myproj              # tears down and prints any runtime log alerts
```

## Safety

- Do not edit files under `~/.local/share/hal` directly; `~/.local/bin/hal` is managed from the `hal` repo via `hal update --self`.
- Avoid mutating user desktop state (closing windows, locking, changing theme/audio) unless asked.
