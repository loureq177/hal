pragma Singleton
import Quickshell
import QtQuick
import "PowerModel.js" as Power
import "widgets"

// What the desktop does: { id, name, icon, run } and maybe desc (only what the name does not
// say), active, confirm, alert, tint, group, keywords (synonyms), bind (its key, by description),
// query (the launcher types it instead of running), argument and hint (what to type after it);
// run returning false keeps the launcher.
Singleton {
	id: root

	readonly property string libexec: Quickshell.env("HOME") + "/.local/libexec/hal/"
	readonly property string localBin: Quickshell.env("HOME") + "/.local/bin/"

	// A script of ~/.local/libexec/hal, with its arguments.
	function script(commandLine: string): void {
		var parts = commandLine.split(/\s+/);
		Hypr.exec([root.libexec + parts[0]].concat(parts.slice(1)));
	}

	// A script in a terminal that stays open on the shell after it, as if typed there.
	function terminal(name: string): void {
		Hypr.exec(["ghostty", "+new-window", "-e", "sh", "-c", root.libexec + name + '; exec "$SHELL"']);
	}

	// Single source of truth for CLI subcommands accepted by launcher `/` execution.
	property var cliCommands: ({})
	readonly property var _cliExcluded: ({ mcp: 1, hook: 1, completions: 1, run: 1 })

	CommandRunner {
		id: cliList
		command: [root.localBin + "hal", "_complete", "commands"]
		onFinished: (code, out) => {
			if (code !== 0)
				return;
			var cmds = {};
			for (const line of out.split("\n")) {
				var name = line.split(":", 1)[0].trim();
				if (name && !root._cliExcluded[name])
					cmds[name] = 1;
			}
			root.cliCommands = cmds;
		}
	}

	Component.onCompleted: cliList.run()

	// Runs `hal <args...>` directly (shared CLI contract for launcher `/` commands).
	function hal(args: var): void {
		Hypr.exec([root.localBin + "hal"].concat(args));
	}

	// Runs `hal <args...>` inside a terminal that stays open on the shell afterwards.
	function halTerminal(args: var): void {
		Hypr.exec(["ghostty", "+new-window", "-e", "sh", "-c", '"$@"; exec "$SHELL"', "sh", root.localBin + "hal"].concat(args));
	}

	// Resolves a data: URI, bundled shell icon ("icons/..."), or freedesktop theme icon name.
	function iconSource(name: string): string {
		if (!name)
			return "";
		if (name.startsWith("data:"))
			return name;
		return name.startsWith("icons/") ? "file://" + Quickshell.shellDir + "/" + name : Quickshell.iconPath(name, true);
	}

	// What a desktop entry runs, as argv.
	function entryCommand(entry: var): var {
		return entry.runInTerminal ? ["ghostty", "+new-window", "-e"].concat(entry.command) : entry.command;
	}

	// What picks from the screen (or locks / suspends) starts once the panel that asked
	// has closed completely, so it is neither in the picture nor frozen mid-fade.
	property var pendingAfterClose: null
	Timer {
		id: closeDelay
		interval: Theme.animNormal + 50
		onTriggered: root.runPendingAfterClose()
	}
	Timer {
		id: closeSettle
		interval: 40
		onTriggered: root.runPendingAfterClose()
	}
	function _invokeAfterClose(task): void {
		if (typeof task === "function")
			task();
		else if (task)
			Hypr.exec(task);
	}
	function runPendingAfterClose(): void {
		closeDelay.stop();
		closeSettle.stop();
		var task = root.pendingAfterClose;
		root.pendingAfterClose = null;
		_invokeAfterClose(task);
	}
	Connections {
		target: Panels
		function onWindowsShownChanged() {
			if (root.pendingAfterClose && Panels.windowsShown === 0) {
				closeDelay.stop();
				closeSettle.restart();
			}
		}
	}
	function afterClose(argvOrFn: var): void {
		Panels.close();
		if (Panels.windowsShown === 0) {
			_invokeAfterClose(argvOrFn);
			return;
		}
		pendingAfterClose = argvOrFn;
		closeSettle.stop();
		closeDelay.restart();
	}

	// Wait for LockScreen's lock-in animation (0.78 * animNormal) to settle before entering sleep.
	Timer {
		id: suspendDelay
		property bool pendingForce: false
		property var pendingBlockers: []
		property var pendingCommand: null
		interval: Math.round(Theme.animNormal * 0.78) + 40
		onTriggered: {
			if (!Panels.locked)
				return;
			if (pendingForce) {
				suspendForce.blockers = pendingBlockers;
				suspendForce.run();
			} else {
				Quickshell.execDetached(pendingCommand ?? ["systemctl", "suspend", "--no-ask-password"]);
			}
		}
	}

	Connections {
		target: Panels
		function onLockedChanged() {
			if (!Panels.locked) {
				suspendDelay.stop();
				if (root.pendingPowerAction !== "")
					root.cancelPendingPower(true);
			}
		}
	}

	// Active logind sleep block inhibitors and optional deferred power action ("when done").
	readonly property var _inhibitCmd: ["busctl", "call", "org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "ListInhibitors", "--json=short"]
	property var _powerState: Power.createState()
	readonly property var sleepBlockers: _powerState.blockers
	readonly property bool sleepBlocked: sleepBlockers.length > 0
	readonly property string sleepBlockerSummary: Power.summarizeBlockers(sleepBlockers)
	readonly property string pendingPowerAction: _powerState.pendingAction
	readonly property var pendingPowerMeta: Power.actionMeta(pendingPowerAction)

	CommandRunner {
		id: inhibitCheck
		mode: "replace"
		command: root._inhibitCmd
	}

	// Polls logind only while a deferred power action is queued (zero idle polling).
	Timer {
		id: powerPollTimer
		interval: Power.POLL_INTERVAL_MS
		repeat: true
		running: root.pendingPowerAction !== ""
		onTriggered: root.refreshSleepBlockers()
	}

	function _handleInhibitPoll(gen: int, code: int, out: string): void {
		var parsed = code === 0 ? Power.parseSleepBlockers(out) : { ok: false, blockers: [] };
		var res = Power.applyPoll(root._powerState, gen, parsed.ok, parsed.blockers);
		if (res.stale)
			return;
		root._powerState = res.state;
		if (res.fire !== "")
			root._executePowerAction(res.fire);
	}

	function _runSuspend(plan: var, force: bool, blockers: var): void {
		if (!plan.lockFirst) {
			if (force) {
				suspendForce.blockers = blockers;
				suspendForce.run();
			} else {
				Quickshell.execDetached(plan.command);
			}
			return;
		}
		suspendDelay.pendingForce = force;
		suspendDelay.pendingBlockers = blockers;
		suspendDelay.pendingCommand = plan.command;
		Panels.lockScreen(false);
		suspendDelay.restart();
	}

	function _executePowerAction(actionId: string): void {
		var plan = Power.executionPlan(actionId, Panels.locked, false);
		if (!plan)
			return;
		if (plan.mode === "suspend")
			_runSuspend(plan, false, []);
		else if (plan.mode === "direct")
			Quickshell.execDetached(plan.command);
		else if (plan.mode === "hyprshutdown")
			shutdown(plan.postCmd, plan.label);
	}

	function refreshSleepBlockers(): void {
		var gen = root._powerState.generation;
		inhibitCheck.run(root._inhibitCmd, {
			done: (code, out) => root._handleInhibitPoll(gen, code, out)
		});
	}

	function queuePower(actionId: string, lockNow): bool {
		var res = Power.queue(root._powerState, actionId);
		if (!res.ok)
			return false;
		inhibitCheck.cancel();
		root._powerState = res.state;
		if (lockNow === undefined ? true : !!lockNow)
			Panels.lockScreen(false);
		return true;
	}

	function cancelPendingPower(notify): string {
		suspendDelay.stop();
		var res = Power.cancel(root._powerState);
		inhibitCheck.cancel();
		root._powerState = res.state;
		if (res.cancelled !== "" && notify) {
			var meta = Power.actionMeta(res.cancelled);
			Quickshell.execDetached(["notify-send", "-a", "System", "-u", "low", "Scheduled " + (meta ? meta.verb : res.cancelled) + " cancelled"]);
		}
		return res.cancelled;
	}

	// Checks logind sleep block inhibitors before locking: when free, plays the lock animation
	// and suspends immediately; when blocked, queues deferred suspend and locks immediately
	// unless `forceNow` was explicitly requested (in which case it attempts `-i` or notifies).
	CommandRunner {
		id: suspendCheck
		mode: "replace"
		property bool forceNow: false
		command: root._inhibitCmd
		onFinished: (code, out) => {
			var parsed = code === 0 ? Power.parseSleepBlockers(out) : { ok: false, blockers: [] };
			var blockers = parsed.ok ? parsed.blockers : [];
			if (blockers.length === 0) {
				root._executePowerAction("suspend");
				return;
			}
			if (!suspendCheck.forceNow) {
				var queued = Power.queue(root._powerState, "suspend", blockers);
				if (queued.ok) {
					inhibitCheck.cancel();
					root._powerState = queued.state;
					Panels.lockScreen(false);
				}
				return;
			}
			root._runSuspend(Power.executionPlan("suspend", Panels.locked, true), true, blockers.map(b => b.label));
		}
	}

	CommandRunner {
		id: suspendForce
		mode: "replace"
		property var blockers: []
		command: ["systemctl", "suspend", "-i", "--no-ask-password"]
		onFinished: code => {
			if (code !== 0)
				Quickshell.execDetached(["notify-send", "-a", "System", "-u", "normal", "Suspend blocked", blockers.join("\n")]);
		}
	}

	function suspend(): void {
		suspendCheck.forceNow = false;
		suspendCheck.run();
	}

	function suspendNow(): void {
		suspendCheck.forceNow = true;
		suspendCheck.run();
	}

	// hyprshutdown closes every app, ends Hyprland, then runs `then`; mesa-egl (the
	// machine's own) keeps it off the sleeping NVIDIA GPU.
	function shutdown(then: string, label: string): void {
		const args = ["hyprshutdown", "--top-label", label].concat(then ? ["--post-cmd", then] : []);
		Hypr.exec(["sh", "-c", 'if [ -x "$0" ]; then exec "$0" "$@"; fi; exec "$@"', root.localBin + "mesa-egl", ...args]);
	}

	function open(panel: string, mode): bool {
		Panels.open(panel, mode, panel === "launcher" ? { clearQuery: true } : undefined);
		return false;
	}

	function get(id: string): var {
		return all.find(c => c.id === id) ?? null;
	}

	function run(id: string): void {
		get(id)?.run();
	}

	// The name the launcher lists a command under.
	function label(c: var): string {
		return c.active ? "Turn off " + c.name : c.name;
	}

	// The most used first: the "/" list shows them in this order, and a name
	// that matches two of them picks the first. IDs align with `hal` CLI subcommands.
	readonly property var all: (Modes.recording ? [
		{ id: "record", group: "capture", name: "Stop recording", icon: "circle-stop", alert: true, run: () => Modes.stopRecording() }
	] : [
		{ id: "record", group: "capture", name: "Record screen", desc: "Computer audio, microphone, webcam", icon: "video", keywords: "video audio mic microphone webcam camera", run: () => open("actions", "record") }
	]).concat([
		{ id: "screenshot", group: "capture", bind: "Capture: Screenshot", name: "Screenshot", desc: "An area, a window or a click for the screen", icon: "camera", run: () => afterClose([localBin + "hal", "screenshot", "region"]) },
		{ id: "dictation", group: "capture", bind: "Capture: Dictation", name: "Dictation", desc: "Types what you say", icon: "audio-lines", active: Modes.dictation !== "", keywords: "speech voice", run: () => hal(["dictation", "toggle"]) },
		{ id: "picker", group: "capture", name: "Color picker", desc: "Copies the hex value", icon: "pipette", run: () => afterClose(["hyprpicker", "-a", "--notify"]) },
		{ id: "ocr", group: "capture", name: "OCR", desc: "Copies text from the screen", icon: "scan-text", run: () => afterClose([localBin + "hal", "ocr"]) },

		{ id: "focus", group: "modes", bind: "System: Focus", name: "Focus", desc: Modes.focusUntil > 0 ? () => Modes.timerText(Modes.focusLeft) + " left" : "Silences notifications", icon: "bell-off", active: Modes.focus, tint: Theme.warning, keywords: "dnd do not disturb silence", query: Modes.focus ? "" : "/focus ", queryOptional: true, argument: Modes.focus ? "" : "duration", hint: "25, 1h 30, 90s", run: () => { Modes.focus = !Modes.focus; } },
		{ id: "now", group: "modes", name: "Now", desc: Modes.nowText !== "" ? () => Modes.nowText : "Pin your current goal in the top bar", icon: "target", keywords: "goal intent task focus anchor", query: "/now ", argument: "goal", hint: "Pay bills, done, clear", run: () => open("actions", "focus") },
		{ id: "nightlight", group: "modes", name: "Warm light", desc: "Turns on at " + Modes.nightStart, icon: "moon", active: Modes.nightLight, tint: Theme.warning, keywords: "night light blue light warmth redshift", run: () => Modes.toggleNightLight() },
		Modes.timerActive
			? { id: "timer", group: "modes", name: "Stop timer", desc: () => Modes.timerText(Modes.timerLeft) + " left", icon: "timer", keywords: "countdown alarm", run: () => hal(["timer", "stop"]) }
			: { id: "timer", group: "modes", name: "Timer", icon: "timer", keywords: "countdown alarm", query: "/timer ", argument: "duration", hint: "25, 1h 30, 90s", run: () => hal(["timer"]) },
		{ id: "awake", group: "modes", name: "Keep awake", icon: "coffee", active: Modes.awake, keywords: "caffeine", run: () => hal(["awake", "toggle"]) }
	].concat(Modes.batteryCareSupported ? [
		{ id: "battery-care", group: "modes", name: "Battery care", desc: "Stops charging short of full to preserve battery health", icon: "battery-medium", active: Modes.batteryCare, tint: Theme.accentGreen, keywords: "battery charge limit threshold conservation care", run: () => hal(["battery-care", "toggle"]) }
	] : [], Settings.powerProfiles.length > 1 ? [
		{ id: "power-profile", group: "modes", name: "Cycle power profile", desc: () => Settings.powerProfileLabel, icon: "gauge", keywords: "power profile performance balanced saver battery cpu tdp", run: () => Settings.cyclePowerProfile() }
	] : [], [

		{ id: "sound", group: "connections", bind: "System: Sound", name: "Sound", desc: "Output, microphone", icon: "volume-2", keywords: "audio speakers headphones input", run: () => open("actions", "sound") },
		{ id: "mic", group: "connections", bind: "Media: Microphone mute", name: Audio.inputMuted ? "Unmute microphone" : "Mute microphone", icon: Audio.inputMuted ? "mic" : "mic-off", keywords: "mic", run: () => Audio.toggleInputMute() },
		{ id: "network", group: "connections", bind: "System: Network", name: "Network", icon: "wifi", keywords: "wifi wireless internet net dns vpn tailscale", run: () => open("actions", "network") },
		{ id: "bluetooth", group: "connections", bind: "System: Bluetooth", name: "Bluetooth", icon: "bluetooth", keywords: "headphones bt", run: () => open("actions", "bluetooth") },
		{ id: "cloud", group: "connections", name: "Cloud drive", desc: "Mount cloud storage as a folder in ~", icon: "cloud", keywords: "rclone google drive onedrive dropbox nextcloud proton sync", run: () => halTerminal(["cloud", "add"]) },

		{ id: "theme", group: "appearance", bind: "System: Theme & wallpaper", name: "Theme", desc: "Switch color scheme and matching wallpaper", icon: "palette", hint: "catppuccin, gruvbox, nord…", keywords: "colors palette dark look appearance", run: () => open("look", "theme") },
		{ id: "wallpaper", group: "appearance", name: "Wallpaper", desc: "Pick a desktop background", icon: "image", keywords: "background picture image look", run: () => open("look", "wallpaper") },
		{ id: "accent", group: "appearance", name: "Accent", desc: "Change the highlight color", icon: "droplet", hint: "reset, #hex", keywords: "accent color highlight tint look", run: () => open("look", "accent") },

		{ id: "settings", group: "system", bind: "System: Settings", name: "Settings", icon: "settings", keywords: "config preferences", run: () => open("launcher", "settings") },
		{ id: "clipboard", group: "system", bind: "Apps & Launcher: Clipboard", name: "Clipboard", icon: "clipboard", keywords: "history paste", run: () => open("launcher", "clipboard") },
		{ id: "emoji", group: "system", bind: "Apps & Launcher: Emoji", name: "Emoji", icon: "smile", keywords: "smiley", run: () => open("launcher", "emoji") },
		{ id: "keys", group: "system", bind: "Apps & Launcher: Shortcuts", name: "Shortcuts", icon: "keyboard", keywords: "shortcuts hotkeys binds", run: () => open("launcher", "keys") },
		{ id: "actions", group: "system", bind: "System: Actions", name: "Actions", desc: "Volume, brightness and the switches", icon: "sliders-horizontal", keywords: "quick settings", run: () => open("actions", "") },
		{ id: "weather", group: "system", bind: "System: Weather", name: "Weather", icon: "cloud-sun", run: () => open("weather", "") },
		{ id: "notifications", group: "system", bind: "System: Toggle notification center", name: "Notifications", icon: "bell", keywords: "notif", run: () => open("notifications", "") },
		{ id: "update", group: "system", name: "Update", desc: "Packages, apps, firmware and hal", icon: "package", keywords: "sysupdate system upgrade", run: () => halTerminal(["update"]) },
		{ id: "cleanup", group: "system", name: "Cleanup", desc: "Caches, orphaned packages, the trash", icon: "trash", keywords: "sysclean clean system", run: () => halTerminal(["cleanup"]) },
		{ id: "reload", group: "system", name: "Reload", desc: "Reload Quickshell or Hyprland", icon: "refresh-cw", hint: "quickshell, hyprland, all", keywords: "restart refresh shell", run: () => hal(["reload", "all"]) },
		{ id: "debug", group: "system", name: "Error watcher", desc: "Watch shell and system runtime errors", icon: "bug", active: Modes.debug, tint: Modes.debugErrors > 0 ? Theme.critical : Theme.warning, hint: "on, off, log, clear", keywords: "debug error watcher errors warnings log diagnostics", run: () => Modes.toggleDebug() }
	], Modes.sandbox ? [
		{ id: "sandbox", group: "system", bind: "Quick Apps: Agent sandbox", name: "Agent sandbox", desc: "Peek at the running agent sandbox", icon: "bot", tint: Theme.accentPurple, keywords: "sandbox agent headless peek preview", run: () => Hypr.toggleSpecial("sandbox", "") }
	] : [], [

		{ id: "power", group: "session", bind: "System: Power menu", name: "Power menu", icon: "power", keywords: "shutdown session", run: () => open("power", "") },
		{ id: "lock", group: "session", bind: "System: Lock screen", name: "Lock", icon: "lock", keywords: "screensaver idle", run: () => Panels.lockScreen() },
		{ id: "suspend", group: "session", name: "Suspend", icon: "bed", run: () => root.suspend() },
		{ id: "logout", group: "session", name: "Log out", icon: "log-out", confirm: "log out", keywords: "logout exit", run: () => shutdown("", "Logging out…") },
		{ id: "reboot", group: "session", name: "Reboot", icon: "rotate-cw", confirm: "reboot", run: () => shutdown("systemctl reboot --no-wall", "Rebooting…") },
		{ id: "poweroff", group: "session", name: "Power off", icon: "power", confirm: "power off", keywords: "shutdown", run: () => shutdown("systemctl poweroff --no-wall", "Powering off…") }
	]))
}
