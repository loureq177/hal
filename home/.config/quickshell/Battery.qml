pragma Singleton
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import QtQuick
import "BatteryModel.js" as BatteryModel
import "widgets"

Singleton {
	id: root

	readonly property var device: UPower.devices.values.find(d => d.isLaptopBattery && d.isPresent) ?? null
	readonly property bool present: device !== null
	readonly property int percent: device ? Math.round(device.percentage * 100) : 0
	// The kernel's word, read here: plugging in a charger can come with no event at all,
	// and UPower then only notices at its next poll, half a minute on.
	property string kernelStatus: ""
	// True when any system Mains/USB* power supply reports online == 1.
	property bool chargerOnline: false
	// The charger's uevent comes at once; the battery's status ~2.3 s later and UPower's
	// ~3 s (2026-11-18). Hold "Discharging" right after an unplug until the battery catches up.
	property bool unplugSettling: false
	readonly property string status: BatteryModel.deriveStatus(kernelStatus, chargerOnline, unplugSettling)
	readonly property bool full: status === "Full"
	readonly property bool charging: status === "Charging"
	readonly property bool onBattery: !chargerOnline && status === "Discharging"
	// On the charger, battery care's "Not charging" too: the charger's event shows at once.
	readonly property bool plugged: chargerOnline || charging || full || status === "Not charging"
	readonly property bool critical: !plugged && percent <= 10
	readonly property bool low: !plugged && percent <= 30
	readonly property color color: critical ? Theme.critical
		: low ? Theme.warning
		: Theme.textMain

	function etaText(seconds: real, suffix: string): string {
		if (!isFinite(seconds) || seconds < 60 || seconds > 48 * 3600)
			return "";
		var mins = Math.round(seconds / 60);
		var h = Math.floor(mins / 60);
		var m = mins % 60;
		var dur = h > 0 ? (m > 0 ? h + "h " + m + "m" : h + "h") : m + "m";
		return dur + " " + suffix;
	}

	readonly property string eta: (charging ? etaText(device?.timeToFull ?? 0, "to full")
		: onBattery ? etaText(device?.timeToEmpty ?? 0, "left")
		: "") || ""

	// What the battery's tip says: the level, charging state, and UPower ETA when plausible.
	readonly property string summary: [percent + "%", full ? "Full" : charging ? "Charging" : "", eta].filter(t => t !== "").join(" · ")

	// Emitted on any kernel power_supply uevent (e.g. swapping USB-C and full-power AC adapters).
	signal powerSupplyChanged()

	// The lowest level warned of: once at 10% and 5%, again after charging; UPower
	// takes over at 2%.
	property int warnedAt: 101
	// Asked once per plug-in / battery-care-off cycle when charging past 80%.
	property bool carePrompted: false

	// Discovered sysfs online files for system Mains/USB* supplies; probed once on startup
	// and on add/remove uevents so steady-state reads use FileView with zero shell forks.
	property var chargerPaths: []
	property var chargerStates: ({})
	property bool suppliesDiscovered: false
	property string rawKernelStatus: ""
	signal reloadChargers()

	// Safety-net fallback poll; udevadm monitor below handles kernel uevents immediately.
	Timer {
		interval: 30000
		running: root.present
		repeat: true
		triggeredOnStart: true
		onTriggered: root.probePower()
	}

	// Power supply uevents, as they come. Die with Quickshell so KillMode=process never orphans udevadm.
	Process {
		id: uevents
		running: root.present
		command: ["setpriv", "--pdeathsig", "TERM", "udevadm", "monitor", "--kernel", "--subsystem-match=power_supply"]
		stdout: SplitParser {
			onRead: line => {
				if (!line.includes("/power_supply/"))
					return;
				root.powerSupplyChanged();
				if (/\b(?:add|remove)\b/.test(line))
					root.discoverSupplies();
				else
					root.probePower();
			}
		}
		onExited: uRestart.start()
	}

	Timer {
		id: uRestart
		interval: 5000
		onTriggered: uevents.running = root.present
	}

	// A charger unplug the battery does not follow: its word after all.
	Timer {
		id: unplugSettle
		interval: 10000
		onTriggered: root.unplugSettling = false
	}

	// Absorb brief USB-C PD renegotiation dropouts before firing a low-battery alert.
	Timer {
		id: lowWarnTimer
		interval: BatteryModel.LOW_WARN_SETTLE_MS
		onTriggered: root.emitLowWarning()
	}

	function applyPowerSample(online: bool, statusText: string): void {
		if (!root.present)
			return;
		var next = BatteryModel.stepUnplugSettle(
			root.chargerOnline, online, statusText, root.unplugSettling
		);
		// Order updates so derived status/onBattery never flicker through an intermediate state.
		if (online) {
			root.chargerOnline = true;
			root.unplugSettling = false;
			root.kernelStatus = statusText;
		} else {
			root.unplugSettling = next.settling;
			root.kernelStatus = statusText;
			root.chargerOnline = false;
		}
		if (next.timer === "restart")
			unplugSettle.restart();
		else if (next.timer === "stop")
			unplugSettle.stop();
	}

	function _commitFiles(): void {
		var online = false;
		for (var i = 0; i < root.chargerPaths.length; i++) {
			var p = root.chargerPaths[i];
			if (!(p in root.chargerStates))
				return;
			if (root.chargerStates[p])
				online = true;
		}
		root.applyPowerSample(online, root.rawKernelStatus);
	}

	FileView {
		id: statusFile
		path: root.present && root.device?.nativePath ? "/sys/class/power_supply/" + root.device.nativePath + "/status" : ""
		printErrors: false
		onLoaded: {
			root.rawKernelStatus = this.text().trim();
			root._commitFiles();
		}
	}

	Instantiator {
		id: chargerFiles
		model: root.present ? root.chargerPaths : []
		delegate: QtObject {
			required property string modelData
			property FileView file: FileView {
				path: modelData
				printErrors: false
				onLoaded: {
					var states = Object.assign({}, root.chargerStates);
					states[modelData] = this.text().trim() === "1";
					root.chargerStates = states;
					root._commitFiles();
				}
				onLoadFailed: {
					var states = Object.assign({}, root.chargerStates);
					states[modelData] = false;
					root.chargerStates = states;
					root._commitFiles();
				}
			}
			property Connections conn: Connections {
				target: root
				function onReloadChargers() {
					file.reload();
				}
			}
		}
	}

	CommandRunner {
		id: supplyDiscovery
		mode: "latest"
		onFinished: (code, out) => {
			if (code !== 0 || !root.present)
				return;
			root.suppliesDiscovered = true;
			var paths = out.split("\n").map(s => s.trim()).filter(s => s !== "");
			var same = paths.length === root.chargerPaths.length
				&& paths.every((p, i) => p === root.chargerPaths[i]);
			if (same) {
				if (statusFile.path !== "")
					statusFile.reload();
				if (paths.length === 0)
					root._commitFiles();
				else
					root.reloadChargers();
				return;
			}
			var nextStates = {};
			for (var i = 0; i < paths.length; i++) {
				if (paths[i] in root.chargerStates)
					nextStates[paths[i]] = root.chargerStates[paths[i]];
			}
			root.chargerStates = nextStates;
			root.chargerPaths = paths;
			if (statusFile.path !== "")
				statusFile.reload();
			if (paths.length === 0)
				root._commitFiles();
		}
	}

	function discoverSupplies(): void {
		if (!root.present)
			return;
		var script =
			'for d in /sys/class/power_supply/*; do\n' +
			'  [ -r "$d/type" ] && [ -r "$d/online" ] || continue\n' +
			'  t=""; IFS= read -r t < "$d/type" 2>/dev/null\n' +
			'  case "$t" in\n' +
			'    Mains|USB*)\n' +
			'      s=""; [ -r "$d/scope" ] && IFS= read -r s < "$d/scope" 2>/dev/null\n' +
			'      [ "$s" = "Device" ] && continue\n' +
			'      printf "%s/online\\n" "$d"\n' +
			'      ;;\n' +
			'  esac\n' +
			'done\n';
		supplyDiscovery.run(["sh", "-c", script], { key: "discover" });
	}

	function probePower(): void {
		if (!root.present)
			return;
		if (!root.suppliesDiscovered && !supplyDiscovery.busy) {
			root.discoverSupplies();
			return;
		}
		if (statusFile.path !== "")
			statusFile.reload();
		root.reloadChargers();
	}

	onDeviceChanged: {
		root.suppliesDiscovered = false;
		if (root.present)
			root.discoverSupplies();
	}
	onPresentChanged: root.syncLowWarning()
	onPercentChanged: {
		root.syncLowWarning();
		careCheck.restart();
	}
	onOnBatteryChanged: root.syncLowWarning()
	onChargerOnlineChanged: root.syncLowWarning()
	onPluggedChanged: careCheck.restart()

	Connections {
		target: Modes
		function onBatteryCareSupportedChanged() { careCheck.restart(); }
		function onBatteryCareChanged() {
			if (Modes.batteryCare) {
				root.carePrompted = false;
				carePrompt.cancel();
			} else {
				careCheck.restart();
			}
		}
	}

	Timer {
		id: careCheck
		interval: 2000
		onTriggered: root.maybePromptBatteryCare()
	}

	CommandRunner {
		id: carePrompt
		onFinished: (code, out) => {
			if (code === 0 && out.trim() === "enable")
				Quickshell.execDetached([Commands.libexec + "battery-care", "on"]);
		}
	}

	function maybePromptBatteryCare(): void {
		if (!root.present || !Modes.batteryCareSupported)
			return;
		if (Modes.batteryCare || (!root.plugged && root.percent < 75)) {
			root.carePrompted = false;
			return;
		}
		if (!root.plugged || root.percent < 80 || root.carePrompted || carePrompt.busy)
			return;
		root.carePrompted = true;
		carePrompt.run([
			"notify-send", "--app-name", "Battery",
			"-i", "battery-good-charging",
			"-A", "enable=Enable",
			"Battery care is off",
			"Battery is at " + root.percent + "% on AC. Enable charge limit to protect battery health?"
		]);
	}

	function syncLowWarning(): void {
		if (!root.present || !root.onBattery || root.chargerOnline) {
			lowWarnTimer.stop();
			if (root.present)
				root.warnedAt = BatteryModel.rearmWarnedAt(root.percent, root.warnedAt);
			else
				root.warnedAt = 101;
			return;
		}
		var level = BatteryModel.pendingLowLevel(root.present, root.onBattery, root.chargerOnline, root.percent, root.warnedAt);
		if (level > 0) {
			if (!lowWarnTimer.running)
				lowWarnTimer.start();
		} else {
			lowWarnTimer.stop();
		}
	}

	function emitLowWarning(): void {
		var level = BatteryModel.pendingLowLevel(root.present, root.onBattery, root.chargerOnline, root.percent, root.warnedAt);
		if (level === 0)
			return;
		root.warnedAt = level;
		// Critical at 5%: through do-not-disturb, and it stays.
		var critical = level === 5;
		Quickshell.execDetached(["notify-send", "--app-name", "Battery", "--urgency", critical ? "critical" : "normal",
			"Battery low", root.percent + "% left" + (critical ? ": plug in the charger" : "")]);
	}

	// KillMode=process keeps child processes alive across quickshell restarts; stop udevadm cleanly.
	Component.onDestruction: {
		uRestart.stop();
		unplugSettle.stop();
		lowWarnTimer.stop();
		supplyDiscovery.cancel();
		uevents.running = false;
	}
}
