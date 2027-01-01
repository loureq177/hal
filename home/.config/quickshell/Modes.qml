pragma Singleton
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import QtQuick
import "DebugLogModel.js" as DebugLog
import "widgets"

// What the session's scripts switched on, from their files in $XDG_RUNTIME_DIR,
// plus Focus mode, screen sharing (Hyprland), and night light (hyprsunset).
Singleton {
	id: root

	readonly property string debugStateDir: Prefs.stateDir + "/shell-debug"
	readonly property bool inSandbox: Quickshell.env("HAL_SANDBOX") === "1"

	// Focus: silences non-critical notifications and optionally dims other windows / blackens wallpaper.
	property bool focus: false
	property double focusFrom: 0
	property double focusUntil: 0
	property int focusLeft: 0
	readonly property bool focusWallpaper: focus && Prefs.values.focusWallpaper
	// Focus or screen share holds toasts back so people watching don't read them.
	readonly property bool quiet: focus || sharing
	signal focusBlocked(string label)

	function _saveFocus(): void {
		focusStore.schedule(() => ({ dnd: root.focus, from: root.focusFrom, until: root.focusUntil }));
	}

	onFocusChanged: {
		_saveFocus();
		if (!focus) {
			focusUntil = 0;
			focusLeft = 0;
		}
		_dimOthers(focus && Prefs.values.focusDim);
		syncFocusBlocks();
	}
	onFocusUntilChanged: _saveFocus()

	function _dimOthers(on: bool): void {
		Hypr.dispatch("function() require(\"hyprland.util\").focus_dim(" + (on ? "true" : "false") + ") end");
	}

	function notifyFocusBlocked(target: string): void {
		var key = String(target || "").trim();
		if (key === "")
			return;
		var sp = Prefs.findSpecial(key.toLowerCase());
		focusBlocked(sp ? (sp.app || sp.title || key) : key);
	}

	function syncFocusBlocks(): void {
		var apps = String(Prefs.values.focusBlockedApps || "");
		var sites = String(Prefs.values.focusBlockedSites || "").trim();
		Hypr.dispatch("function() require(\"hyprland.util\").focus_block_sync("
			+ (root.focus ? "true" : "false") + ", " + JSON.stringify(apps) + ") end");
		if (root.focus && sites !== "")
			focusBlockProc.run([Commands.libexec + "focus-block", "apply", sites]);
		else if (sites !== "" || !root.focus)
			focusBlockProc.run([Commands.libexec + "focus-block", "clear"]);
	}

	CommandRunner {
		id: focusBlockProc
		mode: "replace"
	}

	// On for `minutes` (fractional allowed), or until turned off with 0; `until` a time of its own instead.
	function focusFor(minutes: real, until: double): void {
		focusFrom = Date.now();
		focusUntil = until > 0 ? until : minutes > 0 ? focusFrom + Math.max(1000, Math.round(minutes * 60000)) : 0;
		focus = true;
		tickFocus();
	}

	function tickFocus(): void {
		if (focusUntil <= 0) {
			focusLeft = 0;
			return;
		}
		var left = Math.ceil((focusUntil - Date.now()) / 1000);
		if (left <= 0)
			focus = false;
		else
			focusLeft = Math.max(0, left);
	}

	// A time of day as the bar's clock writes it.
	function clockText(ms: double): string {
		return Qt.formatDateTime(new Date(ms), "hh:mm");
	}

	// Session-scoped in XDG_RUNTIME_DIR: survives shell reloads, resets on reboot so focusWallpaper never hides the wallpaper after restart.
	JsonStore {
		id: focusStore
		path: Prefs.runDir + "/focus.json"
	}

	// Local-first "Now" goal anchor & Next queue (~/.local/state/hal/now.json, written by `hal now`).
	readonly property var nowState: nowMarker.parseJson({ now: "", next: [], doneToday: 0, doneDate: "", hooks: [] })
	readonly property string nowText: String(nowState.now ?? "").trim()
	readonly property var nowNext: Array.isArray(nowState.next) ? nowState.next : []
	readonly property int nowDoneToday: String(nowState.doneDate ?? "") === Qt.formatDate(Panels.now, "yyyy-MM-dd")
		? Math.max(0, Number(nowState.doneToday) || 0) : 0
	readonly property bool nowHasPullHook: Array.isArray(nowState.hooks) && nowState.hooks.includes("pull")

	function reloadNow(): void {
		nowMarker.reload();
	}

	function _runNow(args: var): void {
		nowControl.run([Commands.localBin + "hal", "now"].concat(args), {
			done: () => root.reloadNow()
		});
	}

	function setNow(text: string): void {
		var clean = String(text ?? "").trim();
		if (clean !== "")
			_runNow(["set", clean]);
	}

	function doneNow(promoteNext): void {
		_runNow(promoteNext ? ["done", "--next"] : ["done"]);
	}

	function clearNow(): void {
		_runNow(["clear"]);
	}

	function addNext(text: string): void {
		var clean = String(text ?? "").trim();
		if (clean !== "")
			_runNow(["add", clean]);
	}

	function pickNext(index: int): void {
		_runNow(["next", String(index + 1)]);
	}

	function dropNext(index: int): void {
		_runNow(["drop", String(index + 1)]);
	}

	function pullNow(): void {
		_runNow(["pull"]);
	}
	Connections {
		target: Prefs.values
		function onFocusDimChanged() {
			if (root.focus)
				root._dimOthers(Prefs.values.focusDim);
		}
		function onFocusBlockedAppsChanged() {
			if (root.focus)
				root.syncFocusBlocks();
		}
		function onFocusBlockedSitesChanged() {
			root.syncFocusBlocks();
		}
	}
	readonly property bool batteryCareSupported: batteryCareMarker.loaded
	readonly property bool batteryCare: batteryCareMarker.loaded && batteryCareMarker.state === "on"
	readonly property bool awake: awakeMarker.loaded
	readonly property bool debug: debugMarker.loaded
	readonly property int sandboxPid: {
		if (inSandbox)
			return 0;
		var parsed = sandboxMarker.parseJson(null);
		var pid = parseInt(parsed?.hyprlandPid ?? parsed?.pid ?? 0, 10);
		return isFinite(pid) && pid > 1 ? pid : 0;
	}
	property bool sandboxAlive: false
	readonly property bool sandbox: !inSandbox && sandboxPid > 0 && sandboxAlive

	onSandboxPidChanged: {
		if (sandboxPid <= 0)
			sandboxAlive = false;
	}
	readonly property var debugSummary: debugSummaryMarker.parseJson({ errors: 0, warnings: 0, unique: 0 })
	readonly property int debugErrors: debugClearing ? 0 : (Number(debugSummary.errors) || 0)
	readonly property int debugWarnings: debugClearing ? 0 : (Number(debugSummary.warnings) || 0)
	readonly property int debugCount: debugErrors + debugWarnings
	property var debugEntries: []
	property bool debugLoading: false
	readonly property bool debugClearing: _debugClearPending > 0
	property int _debugClearPending: 0
	property int _debugLogGen: 0
	property bool _debugLogWatching: false

	function setDebugLogWatching(active: bool): void {
		_debugLogWatching = active;
		if (active) {
			_refreshDebugEntries();
		} else {
			_debugLogGen += 1;
			debugLoading = false;
			debugLogReader.cancel();
		}
	}

	function _refreshDebugEntries(): void {
		if (debugClearing)
			return;
		_debugLogGen += 1;
		var gen = _debugLogGen;
		debugLoading = true;
		debugLogReader.run([
			"sh", "-c", '[ -f "$1" ] || exit 0; tail -c "$2" -- "$1" | tail -n "$3"',
			"sh", root.debugStateDir + "/errors.jsonl",
			String(DebugLog.MAX_TAIL_BYTES),
			String(DebugLog.MAX_TAIL_LINES)
		], {
			done: (code, out) => {
				if (gen !== root._debugLogGen || root.debugClearing)
					return;
				root.debugLoading = false;
				root.debugEntries = code === 0 ? DebugLog.parseTail(out, DebugLog.MAX_DISPLAY_ENTRIES, Date.now()) : [];
			}
		});
	}

	function toggleDebug(): void {
		debugControl.run([Commands.libexec + "shell-debug", "toggle"]);
	}

	function setDebug(on: bool): void {
		debugControl.run([Commands.libexec + "shell-debug", on ? "on" : "off"]);
	}

	function clearDebugLog(): void {
		_debugClearPending += 1;
		_debugLogGen += 1;
		debugLoading = false;
		debugLogReader.cancel();
		debugEntries = [];
		debugControl.run([Commands.libexec + "shell-debug", "clear"], {
			done: () => {
				root._debugClearPending = Math.max(0, root._debugClearPending - 1);
				if (root._debugClearPending === 0 && root._debugLogWatching)
					root._refreshDebugEntries();
			}
		});
	}

	function openDebugLog(): void {
		Commands.terminal("shell-debug log");
	}
	readonly property bool recording: recordingMarker.loaded
	readonly property var recordingState: recordingStateMarker.parseJson({ audio: false, mic: false, cam: false })
	readonly property bool recordingAudio: recording ? !!recordingState.audio : Prefs.values.recordAudio
	readonly property bool recordingMic: recording ? !!recordingState.mic : Prefs.values.recordMic
	readonly property bool recordingCam: recording ? !!recordingState.cam : Prefs.values.recordCam
	readonly property bool recordingPortal: recording && recordingMarker.state.split("\n")[1] === "portal"

	function saveRecordCam(posX: int, posY: int, w: int, h: int): void {
		var patch = {};
		if (posX >= 0 && posX <= 1000 && posY >= 0 && posY <= 1000) {
			patch.recordCamX = Math.round(posX);
			patch.recordCamY = Math.round(posY);
		}
		if (w >= 120 && h >= 120) {
			patch.recordCamW = Math.round(w);
			patch.recordCamH = Math.round(h);
		}
		if (Object.keys(patch).length > 0)
			Prefs.setMany(patch);
	}

	function startRecording(): void {
		var custom = Prefs.values.recordMode === "custom";
		var useCam = !custom && Prefs.values.recordCam;
		Commands.afterClose([
			Commands.libexec + "record-screen",
			custom ? "--custom" : "--screen",
			Prefs.values.recordAudio ? "--audio" : "--no-audio",
			Prefs.values.recordMic ? "--mic" : "--no-mic",
			useCam ? "--cam" : "--no-cam",
			"--cam-size=" + Prefs.values.recordCamW + "x" + Prefs.values.recordCamH,
			"--cam-device=" + (Prefs.values.recordCamDevice || "auto")
		]);
	}

	function stopRecording(): void {
		Commands.script("record-screen stop");
	}

	function setRecordSource(kind: string, on: bool): void {
		var key = kind === "audio" ? "recordAudio" : kind === "mic" ? "recordMic" : "recordCam";
		Prefs.set(key, on);
		if (recording)
			recordControl.run([Commands.libexec + "record-screen", "set", kind, on ? "on" : "off"]);
	}

	function setRecordCamDevice(device: string): void {
		var val = device || "auto";
		Prefs.set("recordCamDevice", val);
		if (recording && recordingCam)
			recordControl.run([Commands.libexec + "record-screen", "set", "cam-device", val]);
	}
	// "recording", "transcribing", or "" while it is off.
	readonly property string dictation: dictationMarker.loaded ? dictationMarker.state : ""
	// Rolling voice waveform timeline streamed by dictation-model.py while recording:
	// first token is a monotonic frame counter, followed by oldest->newest amplitude samples (0..1).
	readonly property var dictationWaveState: {
		if (dictation !== "recording" || !dictationBandsMarker.loaded || dictationBandsMarker.state === "")
			return { tick: 0, samples: [] };
		var parts = dictationBandsMarker.state.split(/\s+/);
		var tick = parseInt(parts[0], 10);
		if (!isFinite(tick))
			return { tick: 0, samples: [] };
		var samples = parts.slice(1).map(v => {
			var n = Number(v);
			return isFinite(n) ? Math.max(0, Math.min(1, n)) : 0;
		});
		return { tick: tick, samples: samples };
	}
	readonly property int dictationWaveTick: dictationWaveState.tick
	readonly property var dictationWave: dictationWaveState.samples
	property int screencasts: 0
	// A screenshot is a capture too, over in a moment: a share is one that lasts a second.
	// Hyprland emits screencastv2>>0 after 500ms without a frame, so once sharing is active
	// hold across gaps up to 1.5s to avoid flickering on ~1Hz static-screen updates.
	property bool sharing: false
	// An app holding the camera open, two looks in a row (a browser opens it a moment to list it).
	// Nothing tells when, so it is looked for only during a call.
	property bool camera: false
	readonly property bool inCall: Audio.micInUse || sharing
	readonly property bool capturing: screencasts > 0
	onCapturingChanged: {
		if (!capturing) {
			shareGap.restart();
		} else {
			shareGap.stop();
			if (!sharing && !shareStart.running)
				shareStart.start();
		}
	}

	function stopSharing(): void {
		shareStopControl.run([Commands.libexec + "stop-screenshare"], {
			done: code => {
				if (code === 0) {
					shareStart.stop();
					shareGap.stop();
					root.screencasts = 0;
					root.sharing = false;
				}
			}
		});
	}
	// The countdown of ~/.local/libexec/hal/timer: seconds left, 0 while off.
	readonly property real timerStart: timerMarker.loaded ? timerMarker.start : 0
	readonly property real timerEnd: timerMarker.loaded ? timerMarker.end : 0
	property int timerLeft: 0
	readonly property bool timerActive: timerLeft > 0
	readonly property real timerFraction: timerEnd > timerStart ? timerLeft / (timerEnd - timerStart) : 0
	// Just started, or a minute to go: said once over a fullscreen window too (Osd).
	signal timerMoment()

	function timerText(s: int): string {
		var h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60;
		var pad = n => (n < 10 ? "0" : "") + n;
		return (h > 0 ? h + ":" + pad(m) : m) + ":" + pad(s % 60);
	}

	function tickTimer(): void {
		var ms = timerEnd * 1000 - Date.now();
		var left = Math.max(0, Math.ceil(ms / 1000));
		if (left === 60 && timerLeft > 60 && timerEnd - timerStart > 120)
			timerMoment();
		timerLeft = left;
		if (left > 0) {
			// Round up sub-millisecond remainders so Timer.interval (int) never truncates to 0 ms.
			timerTick.interval = Math.ceil(ms % 1000) || 1000;
			timerTick.restart();
		}
	}

	onTimerEndChanged: {
		tickTimer();
		if (timerLeft > 0 && Date.now() / 1000 - timerStart < 5)
			timerMoment();
	}

	property bool nightLight: false
	// What the schedule turns it on at (hyprsunset.conf): 5500 K weakest (0%), 2500 K strongest (100%).
	readonly property int nightLightNeutral: 6000
	readonly property int nightLightWeakest: 5500
	readonly property int nightLightStrongest: 2500
	readonly property int nightLightRampSec: 15
	readonly property int defaultNightLightKelvin: 4500
	property int nightLightKelvin: defaultNightLightKelvin
	property int nightLightCurrentKelvin: nightLightNeutral
	readonly property int nightLightStrength: Math.round((nightLightWeakest - nightLightKelvin) / ((nightLightWeakest - nightLightStrongest) / 100))
	// Canonical "HH:MM" schedule times (zero-padded); hyprsunset.conf.example's by default.
	readonly property string defaultNightStart: "20:00"
	readonly property string defaultDayStart: "06:00"
	property string nightStart: defaultNightStart
	property string dayStart: defaultDayStart
	// hyprsunset reads its schedule only at start, and restarting passes through neutral:
	// wait until neutral (or restart immediately when already off).
	property bool reloadPending: false

	function padClock(hhmm: string): string {
		var m = String(hhmm ?? "").trim().match(/^(\d{1,2}):(\d{1,2})$/);
		if (!m)
			return "";
		var h = parseInt(m[1], 10);
		var min = parseInt(m[2], 10);
		if (h < 0 || h > 23 || min < 0 || min > 59)
			return "";
		return String(h).padStart(2, "0") + ":" + String(min).padStart(2, "0");
	}

	function kelvinFor(percent: real): int {
		var k = nightLightWeakest - percent / 100 * (nightLightWeakest - nightLightStrongest);
		return Math.max(nightLightStrongest, Math.min(nightLightWeakest, Math.round(k / 100) * 100));
	}

	function writeNightLightConfig(): void {
		nightLightConfig.setText(
			"max-gamma = 150\n\n"
			+ "profile {\n    time = " + dayStart + "\n    identity = true\n}\n\n"
			+ "profile {\n    time = " + nightStart + "\n    temperature = " + nightLightKelvin + "\n}\n"
		);
		reloadPending = true;
		reloadIfNeutral();
	}

	function setSchedule(on: string, off: string): bool {
		var start = padClock(on);
		var end = padClock(off);
		if (start === "" || end === "")
			return false;
		nightStart = start;
		dayStart = end;
		writeNightLightConfig();
		return true;
	}

	function readNightLight(): void {
		if (!nightLightQuery.busy)
			nightLightQuery.run();
	}

	// Single-flight hyprsunset command: slider drags and ramp steps coalesce to the latest value.
	function sendNightLight(k: int): void {
		nightLightApply.run(["hyprctl", "hyprsunset", "temperature", String(k)]);
	}

	function _rampTriggerSec(hhmm: string): int {
		var parts = hhmm.split(":").map(Number);
		return (((parts[0] || 0) * 3600 + (parts[1] || 0) * 60) - nightLightRampSec + 86400) % 86400;
	}

	function _nowSec(now: date): int {
		return now.getHours() * 3600 + now.getMinutes() * 60 + now.getSeconds();
	}

	// Milliseconds until the next scheduled night-light ramp trigger (always > 0).
	function nextRampMs(now: date): int {
		var sec = _nowSec(now);
		var ms = now.getMilliseconds();
		var deltaMs = hhmm => {
			var d = ((_rampTriggerSec(hhmm) - sec + 86400) % 86400) * 1000 - ms;
			return d <= 0 ? d + 86400000 : d;
		};
		return Math.min(deltaMs(nightStart), deltaMs(dayStart));
	}

	function _finishNightLightRamp(toOn: bool, targetK: int): void {
		nightLightRamp.stop();
		nightLightCurrentKelvin = targetK;
		if (toOn)
			sendNightLight(targetK);
		else
			nightLightApply.run(["sh", "-c", "hyprctl hyprsunset temperature 6000 && hyprctl hyprsunset identity"]);
		reloadIfNeutral();
	}

	function startNightLightRamp(toOn: bool, durationMs: int): void {
		var targetK = toOn ? nightLightKelvin : nightLightNeutral;
		nightLight = toOn;
		nightLightRamp.from = nightLightCurrentKelvin;
		nightLightRamp.to = targetK;
		nightLightRamp.targetOn = toOn;
		nightLightRamp.startMs = Date.now();
		nightLightRamp.durationMs = durationMs;
		if (nightLightRamp.from === targetK) {
			_finishNightLightRamp(toOn, targetK);
			return;
		}
		nightLightRamp.restart();
		stepNightLightRamp();
	}

	function stepNightLightRamp(): void {
		var t = Math.min(1, (Date.now() - nightLightRamp.startMs) / Math.max(1, nightLightRamp.durationMs));
		if (t >= 1) {
			_finishNightLightRamp(nightLightRamp.targetOn, nightLightRamp.to);
			return;
		}
		var eased = t * t * (3 - 2 * t);
		var k = Math.round(nightLightRamp.from + (nightLightRamp.to - nightLightRamp.from) * eased);
		if (k !== nightLightCurrentKelvin) {
			nightLightCurrentKelvin = k;
			sendNightLight(k);
		}
	}

	Timer {
		id: nightLightRamp
		property int from: root.nightLightNeutral
		property int to: root.nightLightNeutral
		property bool targetOn: false
		property double startMs: 0
		property int durationMs: root.nightLightRampSec * 1000
		property string lastTrigger: ""
		interval: 250
		repeat: true
		onTriggered: root.stepNightLightRamp()
	}

	// Shared 1 Hz clock: ticks Focus countdown and triggers scheduled night-light ramps.
	property bool nightLightQueried: false

	function _nightSlot(now: var): var {
		var sec = _nowSec(now);
		var nightAt = _rampTriggerSec(nightStart);
		var dayAt = _rampTriggerSec(dayStart);
		var inNight = nightAt < dayAt ? (sec >= nightAt && sec < dayAt) : (sec >= nightAt || sec < dayAt);
		var anchor = new Date(now.getFullYear(), now.getMonth(), now.getDate());
		if (inNight && nightAt > dayAt && sec < dayAt)
			anchor.setDate(anchor.getDate() - 1);
		return {
			inNight: inNight,
			key: anchor.getFullYear() + "-" + anchor.getMonth() + "-" + anchor.getDate() + ":" + (inNight ? "night" : "day"),
		};
	}

	Connections {
		target: Panels
		function onNowChanged() {
			root.tickFocus();
			if (!root.nightLightQueried)
				return;
			var slot = root._nightSlot(Panels.now);
			if (slot.inNight === root.nightLight) {
				nightLightRamp.lastTrigger = slot.key;
				return;
			}
			if (nightLightRamp.lastTrigger !== slot.key) {
				nightLightRamp.lastTrigger = slot.key;
				root.startNightLightRamp(slot.inNight, root.nightLightRampSec * 1000);
			}
		}
	}

	CommandRunner {
		id: nightLightApply
	}

	// Until the schedule's next change, fading smoothly so the eyes adapt.
	function toggleNightLight(): void {
		nightLightRamp.lastTrigger = _nightSlot(Panels.now).key;
		startNightLightRamp(!nightLight, nightLightRampSec * 1000);
	}

	// On at once when dragging the slider; kept for the schedule once the slider rests.
	function setNightLightKelvin(kelvin: int): void {
		if (kelvin === nightLightKelvin && nightLight && !nightLightRamp.running)
			return;
		nightLightRamp.lastTrigger = _nightSlot(Panels.now).key;
		nightLightRamp.stop();
		nightLight = true;
		nightLightKelvin = kelvin;
		nightLightCurrentKelvin = kelvin;
		sendNightLight(kelvin);
		nightLightSave.restart();
	}

	function resetNightLightKelvin(): void {
		if (nightLightKelvin === defaultNightLightKelvin)
			return;
		if (nightLight) {
			setNightLightKelvin(defaultNightLightKelvin);
		} else {
			nightLightKelvin = defaultNightLightKelvin;
			writeNightLightConfig();
		}
	}

	function reloadIfNeutral(): void {
		if (!reloadPending || nightLight || nightLightRamp.running)
			return;
		reloadPending = false;
		nightLightApply.run(["systemctl", "--user", "try-restart", "hyprsunset.service"]);
	}

	CommandRunner {
		id: nightLightQuery
		command: ["hyprctl", "hyprsunset", "temperature"]
		onFinished: (code, out) => {
			root.nightLightQueried = true;
			if (nightLightRamp.running)
				return;
			var k = parseInt(out);
			if (!isNaN(k)) {
				root.nightLightCurrentKelvin = k;
				root.nightLight = k < root.nightLightNeutral;
			}
			root.reloadIfNeutral();
		}
	}

	Timer {
		id: shareStart
		interval: 1000
		onTriggered: root.sharing = true
	}

	Timer {
		id: shareGap
		// Stay below shareStart (1000ms) before sharing latches so quick screenshots don't trip it.
		interval: root.sharing ? 1500 : 400
		onTriggered: {
			shareStart.stop();
			root.sharing = false;
		}
	}

	CommandRunner {
		id: shareStopControl
	}

	// On each whole second left.
	Timer {
		id: timerTick
		onTriggered: root.tickTimer()
	}

	Timer {
		running: root.inCall
		interval: 2000
		repeat: true
		triggeredOnStart: true
		onTriggered: {
			if (!cameraLook.busy)
				cameraLook.run();
		}
		onRunningChanged: {
			if (!running) {
				cameraLook.seen = 0;
				root.camera = false;
			}
		}
	}

	CommandRunner {
		id: cameraLook
		property int seen: 0
		command: ["sh", "-c", "fuser -s /dev/video*"]
		onFinished: code => {
			seen = code === 0 ? seen + 1 : 0;
			root.camera = root.inCall && seen >= 2;
		}
	}

	FileView {
		id: nightLightConfig
		path: Prefs.configDir + "/hypr/hyprsunset.conf"
		blockLoading: true
		printErrors: false
		// In place: it may be a link into the machine's own files.
		atomicWrites: false
		onLoaded: {
			var found = /temperature\s*=\s*(\d+)/.exec(text());
			if (found)
				root.nightLightKelvin = parseInt(found[1]);
			for (const p of text().match(/profile\s*\{[^}]*\}/g) ?? []) {
				var time = /time\s*=\s*([0-9]{1,2}:[0-9]{2})/.exec(p);
				if (time && /identity\s*=\s*true/.test(p))
					root.dayStart = root.padClock(time[1]);
				else if (time)
					root.nightStart = root.padClock(time[1]);
			}
		}
	}

	Timer {
		id: nightLightSave
		interval: 500
		onTriggered: root.writeNightLightConfig()
	}

	component Marker: FileView {
		id: markerView
		property string state: ""
		printErrors: false
		watchChanges: true
		onFileChanged: _debounce.restart()
		onLoaded: state = text().trim()
		onLoadFailed: state = ""

		property Timer _debounce: Timer {
			interval: 25
			onTriggered: markerView.reload()
		}

		function parseJson(fallback): var {
			if (!loaded || state === "")
				return fallback;
			try {
				var parsed = JSON.parse(state);
				return parsed && typeof parsed === "object" ? parsed : fallback;
			} catch (e) {
				return fallback;
			}
		}
	}

	CommandRunner {
		id: recordControl
		mode: "queue"
	}

	CommandRunner {
		id: nowControl
		mode: "queue"
	}

	Marker { id: nowMarker; path: Prefs.stateDir + "/hal/now.json" }

	Marker { id: awakeMarker; path: Prefs.runDir + "/awake_inhibit.pid" }
	Marker { id: recordingMarker; path: Prefs.runDir + "/recording_status" }
	Marker { id: recordingStateMarker; path: Prefs.runDir + "/recording_state" }
	Marker { id: dictationMarker; path: Prefs.runDir + "/dictation" }
	Marker { id: dictationBandsMarker; path: Prefs.runDir + "/dictation_bands" }
	Marker { id: batteryCareMarker; path: Prefs.runDir + "/battery_care" }
	CommandRunner {
		id: debugControl
		mode: "queue"
	}

	CommandRunner {
		id: debugLogReader
		mode: "replace"
	}

	Marker { id: debugMarker; path: Prefs.runDir + "/shell_debug" }
	Marker {
		id: debugSummaryMarker
		path: root.debugStateDir + "/summary.json"
		onStateChanged: {
			if (root._debugLogWatching && !root.debugClearing)
				root._refreshDebugEntries();
		}
	}
	// AI-Agent Attention Queue ($XDG_RUNTIME_DIR/hal_agents.json): watched live with Focus batching.
	readonly property var agentState: {
		var empty = { working: 0, needsYou: 0, done: 0, total: 0, label: "", items: [] };
		var parsed = agentsMarker.parseJson(null);
		return parsed && typeof parsed === "object" && Array.isArray(parsed.items) ? parsed : empty;
	}
	readonly property var agentItems: agentState.items
	onAgentItemsChanged: _onAgentsUpdated()
	readonly property int agentsWorking: Number(agentState.working) || 0
	readonly property int agentsNeedsYou: Number(agentState.needsYou) || 0
	readonly property int agentsDone: Number(agentState.done) || 0
	readonly property int agentsCount: Number(agentState.total) || 0
	readonly property string agentsLabel: String(agentState.label || "")
	property var _seenNeedsYouIds: []
	property var _heldAgentIds: []

	onQuietChanged: {
		if (!quiet && _heldAgentIds.length > 0) {
			var waiting = agentItems.filter(a => a.state === "needs-you" && _heldAgentIds.includes(a.id));
			_heldAgentIds = [];
			if (waiting.length > 0) {
				var names = waiting.map(a => a.name || a.id).slice(0, 3).join(", ");
				var title = waiting.length === 1 ? "1 agent needs your input" : waiting.length + " agents need your input";
				Quickshell.execDetached(["notify-send", "-a", "Agents", "-u", "normal", title, names]);
			}
		}
	}

	function _onAgentsUpdated(): void {
		var curNeeds = agentItems.filter(a => a.state === "needs-you").map(a => String(a.id));
		var arrived = curNeeds.filter(id => !_seenNeedsYouIds.includes(id));
		_seenNeedsYouIds = curNeeds;
		if (arrived.length > 0 && quiet) {
			var merged = _heldAgentIds.slice();
			for (var id of arrived) {
				if (!merged.includes(id))
					merged.push(id);
			}
			_heldAgentIds = merged;
		}
	}

	function jumpToAgent(item: var): void {
		var target = String(item?.target || "").trim();
		if (target === "")
			return;
		if (target.startsWith("0x"))
			Hypr.focusWhenFree(target);
		else if (target.includes("://"))
			Hypr.exec(["xdg-open", target]);
		else
			Hypr.focusApp(target, String(item?.name || ""));
	}

	function dismissAgent(id: string): void {
		if (!id)
			return;
		agentControl.run([Commands.localBin + "hal", "agents", "remove", id]);
	}

	function clearAgents(scope: string): void {
		agentControl.run([Commands.localBin + "hal", "agents", "clear", scope || "done"]);
	}

	CommandRunner {
		id: agentControl
		mode: "queue"
	}

	Marker {
		id: agentsMarker
		path: Prefs.runDir + "/hal_agents.json"
	}

	Marker { id: sandboxMarker; path: Prefs.runDir + "/hal_sandbox" }

	FileView {
		id: sandboxProcStat
		path: !root.inSandbox && root.sandboxPid > 0 ? ("/proc/" + root.sandboxPid + "/stat") : ""
		printErrors: false
		onLoaded: root.sandboxAlive = text().includes("(Hyprland)") && !/\)\s+Z\b/.test(text())
		onLoadFailed: root.sandboxAlive = false
	}

	Timer {
		id: sandboxAlivePoll
		interval: 3000
		repeat: true
		running: !root.inSandbox && root.sandboxPid > 0
		onTriggered: sandboxProcStat.reload()
	}

	Marker {
		id: timerMarker
		property real start: 0
		property real end: 0
		path: Prefs.runDir + "/timer"
		onLoaded: {
			var t = text().trim().split(" ");
			start = Number(t[0]) || 0;
			end = Number(t[1]) || 0;
		}
	}

	// UPower keeps the charge limit across reboots; the marker is per session.
	Component.onCompleted: {
		var saved = focusStore.read(null);
		if (saved && saved.dnd && (saved.until === 0 || saved.until > Date.now())) {
			focusFrom = Number(saved.from) || 0;
			focusUntil = Number(saved.until) || 0;
			focus = true;
			tickFocus();
		} else {
			_dimOthers(false);
		}
		if (!inSandbox) {
			Quickshell.execDetached([Commands.libexec + "battery-care", "--sync"]);
			readNightLight();
		}
	}

	Connections {
		target: Hyprland
		function onRawEvent(ev) {
			if (root.inSandbox || ev.name !== "screencastv2")
				return;
			var on = String(ev.data ?? "").split(",")[0] === "1";
			root.screencasts = Math.max(0, root.screencasts + (on ? 1 : -1));
		}
	}

	// Ghostty's effects follow the power source (Battery's fast uevent path, not slow UPower).
	Connections {
		target: Battery
		function onOnBatteryChanged() { effectsSync.restart(); }
	}

	Timer {
		id: effectsSync
		running: !root.inSandbox
		onTriggered: Quickshell.execDetached(["sh", "-c", '[ -x "$1" ] && exec "$1"', "sh", Commands.localBin + "ghostty-effects"])
	}
}
