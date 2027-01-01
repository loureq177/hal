pragma Singleton
pragma ComponentBehavior: Bound
import Quickshell
import Quickshell.Hyprland
import Quickshell.Services.Mpris
import Quickshell.Services.Pipewire
import QtQuick
import "AudioModel.js" as AudioModel
import "widgets"

// The default output and input. Their `audio` holds the volume (0..1) and
// mute, with real values once the node is `ready`.
Singleton {
	id: root

	readonly property PwNode sink: Pipewire.defaultAudioSink
	readonly property PwNode source: Pipewire.defaultAudioSource
	readonly property bool ready: sink?.ready ?? false
	readonly property bool muted: sink?.audio?.muted ?? false
	// Percent.
	readonly property int volume: Math.round(Math.min(1, sink?.audio?.volume ?? 0) * 100)
	readonly property bool inputMuted: source?.audio?.muted ?? false
	readonly property int inputVolume: Math.round(Math.min(1, source?.audio?.volume ?? 0) * 100)
	// Apps listening to the microphone: a call. Dictation (pw-record) and the recording's loopback aside.
	readonly property var micCaptureNodes: AudioModel.micCaptureNodes(micLinks.linkGroups)
	readonly property var micAppKeys: AudioModel.collectMicKeys(micCaptureNodes)
	readonly property bool micInUse: micCaptureNodes.length > 0
	// Muted from the call's pill: on again once the call ends, so dictation hears it.
	property bool mutedForCall: false
	readonly property string icon: muted ? "volume-x" : volume <= 1 ? "volume" : volume <= 50 ? "volume-1" : "volume-2"
	// How loud the microphone is while dictating, 0..1: from a quiet room (-30 dB) to -6 dB.
	// Quickshell's peak is the sample's cube root, 0.32 and 0.8 here.
	// Updated imperatively (not a declarative binding) so hot-reload teardown of PwNodePeakMonitor
	// never triggers Qt6's dead-context "Unable to assign [undefined] to double" warning.
	property real micLevel: 0
	// Live output level while non-system audio plays, 0..1.
	property real outputLevel: 0
	// Live 9-band frequency spectrum (bass -> treble, 0..1) while bar equalizer is shown.
	property var spectrum: [0, 0, 0, 0, 0, 0, 0, 0, 0]
	property bool spectrumActive: false
	// Tracks whether non-silent audio is actively reaching the sink (clears ~280 ms after pause
	// instead of waiting 4-5 s for browsers/Spotify to cork their PipeWire stream).
	property bool sinkAudible: false

	readonly property bool sinkCanPeak: AudioModel.supportsStereoPeak(root.sink, PwAudioChannel.FrontLeft, PwAudioChannel.FrontRight)
	readonly property bool sourceCanPeak: AudioModel.supportsStereoPeak(root.source, PwAudioChannel.FrontLeft, PwAudioChannel.FrontRight)

	function syncMicLevel(): void {
		var p = micPeak && micPeak.enabled ? micPeak.peak : NaN;
		micLevel = isFinite(p) ? Math.max(0, Math.min(1, (p - 0.28) / 0.52)) : 0;
	}

	function syncOutputLevel(): void {
		var p = sinkPeak && sinkPeak.enabled ? sinkPeak.peak : NaN;
		outputLevel = playing && !muted && isFinite(p) ? Math.max(0, Math.min(1, (p - 0.08) / 0.72)) : 0;
	}

	onPlayingChanged: syncOutputLevel()
	onMutedChanged: {
		if (muted) {
			silenceHold.stop();
			sinkAudible = false;
		}
		syncOutputLevel();
	}

	// A key pressed past 0 or 100: the OSD bounces that way.
	signal atLimit(int direction)
	// Media transport key pressed (play, pause, next, previous): drives Media OSD.
	signal mediaTriggered(string action, string label)

	function _clampVol(percent: real): real {
		return Math.max(0, Math.min(100, Math.round(percent))) / 100;
	}

	function _patchMap(map: var, key, val): var {
		var next = Object.assign({}, map);
		if (val === undefined)
			delete next[key];
		else
			next[key] = val;
		return next;
	}

	function _idSet(list: var): var {
		var ids = {};
		for (var item of (list ?? []))
			ids[item.id] = true;
		return ids;
	}

	function _activeLinkIds(links: var): var {
		var ids = {};
		for (var l of (links ?? [])) {
			if (l.state === PwLinkState.Active && l.source)
				ids[l.source.id] = true;
		}
		return ids;
	}

	function playClick(): void {
		if (!root.muted)
			Quickshell.execDetached(["pw-play", "/usr/share/sounds/freedesktop/stereo/audio-volume-change.oga"]);
	}

	function step(delta: int): void {
		if (!sink?.audio)
			return;
		var edge = (delta > 0 && volume >= 100) || (delta < 0 && volume <= 0);
		if (edge) {
			atLimit(Math.sign(delta));
			return;
		}
		sink.audio.volume = _clampVol(volume + delta);
		playClick();
	}

	function setVolume(percent: real): void {
		if (!sink?.audio)
			return;
		sink.audio.volume = _clampVol(percent);
		volumeSound.restart();
	}

	function toggleMute(): void {
		if (!sink?.audio)
			return;
		sink.audio.muted = !sink.audio.muted;
		volumeSound.restart();
	}

	function setInputVolume(percent: real): void {
		if (source?.audio)
			source.audio.volume = _clampVol(percent);
	}

	function toggleInputMute(): void {
		if (source?.audio)
			source.audio.muted = !source.audio.muted;
	}

	function setCallMute(on: bool): void {
		mutedForCall = on;
		if (inputMuted !== on)
			toggleInputMute();
	}

	function toggleCallMute(): void {
		setCallMute(!inputMuted);
	}

	onMicInUseChanged: {
		if (micInUse)
			callEnd.stop();
		else if (mutedForCall)
			callEnd.restart();
	}

	// An app may close its stream and open another: the call ends after a pause.
	Timer {
		id: callEnd
		interval: 3000
		onTriggered: {
			if (root.mutedForCall && root.inputMuted)
				root.toggleInputMute();
			root.mutedForCall = false;
		}
	}

	PwNodeLinkTracker {
		id: micLinks
		node: root.source
	}

	// The output or the input, by the node's id.
	function choose(id: int): void {
		var node = (Pipewire.nodes.values ?? []).find(n => n.id === id);
		if (!node)
			return;
		if (node.isSink)
			Pipewire.preferredDefaultAudioSink = node;
		else
			Pipewire.preferredDefaultAudioSource = node;
	}

	// Playback client streams selected solely on immutable registry fields so PwObjectTracker
	// binds each stream once and never unbinds/rebinds when bound properties populate.
	readonly property var trackedStreams: (Pipewire.nodes.values ?? []).filter(n => AudioModel.isTrackablePlaybackStream(n))

	// All non-ignored playback client streams (after bound PipeWire properties are inspected).
	readonly property var rawStreams: (root.trackedStreams ?? []).filter(n => !AudioModel.isHardIgnored(n))

	// Links from tracked playback streams to real output sinks (excludes record_mix & peak monitors).
	// Keyed on trackedStreams (not rawStreams) so PwObjectTracker never depends on bound properties.
	readonly property var trackedStreamLinks: {
		var ids = _idSet(root.trackedStreams);
		return (Pipewire.links.values ?? []).filter(l => AudioModel.isRealSinkLink(l, ids));
	}

	// Stream IDs that proved sustained audible playback (so unlabeled non-MPRIS apps like games
	// or mpv stay listed even when later paused, while brief notification chimes never enter).
	property var qualifiedStreamIds: ({})

	function markStreamQualified(id: int): void {
		if (!qualifiedStreamIds[id])
			qualifiedStreamIds = _patchMap(qualifiedStreamIds, id, true);
	}

	onRawStreamsChanged: {
		var pruned = AudioModel.pruneQualifiedIds(qualifiedStreamIds, rawStreams);
		if (pruned !== null)
			qualifiedStreamIds = pruned;
	}

	// True when the stream's MPRIS player represents real media (playing or has a track title),
	// not an idle browser MPRIS stub that only advertises canPlay=true.
	function hasActiveMpris(node: var): bool {
		var p = mprisFor(node);
		return !!p && (p.isPlaying || String(p.trackTitle || "").trim() !== "");
	}

	// Qualified playback client streams: explicit media/game/call roles, active MPRIS players,
	// voice-call apps capturing the mic, or unlabeled streams that proved sustained audible output.
	readonly property var streams: (root.rawStreams ?? []).filter(n =>
		AudioModel.isQualifiedStream(n, root.hasActiveMpris(n), root.micAppKeys, root.qualifiedStreamIds)
	).sort((a, b) => streamTitle(a).localeCompare(streamTitle(b)) || a.id - b.id)

	// Unlabeled non-MPRIS streams currently linked Active to a real sink; monitored briefly so
	// real media/games qualify after sustained audio while short notification chimes are dropped.
	readonly property var candidateStreams: {
		var activeIds = _activeLinkIds(root.trackedStreamLinks);
		return (root.rawStreams ?? []).filter(n =>
			n.ready
			&& activeIds[n.id]
			&& !(n.audio?.muted ?? false)
			&& !AudioModel.isQualifiedStream(n, root.hasActiveMpris(n), root.micAppKeys, root.qualifiedStreamIds)
		);
	}

	// Links from qualified playback streams to real output sinks.
	readonly property var streamLinks: {
		var ids = _idSet(root.streams);
		return (root.trackedStreamLinks ?? []).filter(l => l.source && ids[l.source.id]);
	}

	// Non-system playback streams with an Active PipeWire link and not per-app muted.
	readonly property var linkActiveStreams: {
		var activeIds = _activeLinkIds(root.streamLinks);
		return (root.streams ?? []).filter(n => activeIds[n.id] && !(n.audio?.muted ?? false));
	}

	// Recency counter per MPRIS dbusName so pausing a player preserves MRU order instead of
	// snapping back to alphabetical order.
	property var playerLastActive: ({})
	property int playerSeq: 0

	function touchPlayer(dbusName: string): void {
		if (!dbusName)
			return;
		playerSeq += 1;
		playerLastActive = _patchMap(playerLastActive, dbusName, playerSeq);
	}

	// All active/usable MPRIS players (excluding playerctld, ignored system utilities, and idle
	// empty browser shells with PlaybackStatus=Stopped, CanPlay=false, and no track title),
	// playing first, then MRU.
	readonly property var mprisPlayers: (Mpris.players.values ?? [])
		.filter(p => p && !AudioModel.isIgnoredMprisPlayer(p)
			&& (p.isPlaying || p.canPlay || String(p.trackTitle || "").trim() !== ""))
		.sort((a, b) => (b.isPlaying ? 1 : 0) - (a.isPlaying ? 1 : 0)
			|| (root.playerLastActive[b.dbusName] ?? 0) - (root.playerLastActive[a.dbusName] ?? 0)
			|| String(a.identity || "").localeCompare(String(b.identity || "")))

	// Non-MPRIS qualified streams with an Active PipeWire link and not per-app muted.
	readonly property var externalActiveStreams: (root.linkActiveStreams ?? []).filter(n => !root.mprisFor(n))

	// IDs of non-MPRIS active streams currently producing audible audio so silent lingering
	// Active links (e.g. paused games) do not falsely pause MPRIS playback.
	property var audibleExternalStreamIds: ({})
	property var singletonState: AudioModel.createSingletonState()
	property var playbackOsdState: AudioModel.createPlaybackOsdState()
	property bool singletonReady: false

	function setExternalStreamAudible(id: int, audible: bool): void {
		if (id < 0 || !!audibleExternalStreamIds[id] === audible)
			return;
		audibleExternalStreamIds = _patchMap(audibleExternalStreamIds, id, audible ? true : undefined);
		reconcileSingletonPlayback();
	}

	onExternalActiveStreamsChanged: {
		var pruned = AudioModel.pruneQualifiedIds(audibleExternalStreamIds, externalActiveStreams);
		if (pruned !== null) {
			audibleExternalStreamIds = pruned;
			reconcileSingletonPlayback();
		}
	}

	onMprisPlayersChanged: {
		reconcileSingletonPlayback();
		reconcilePlaybackOsd();
	}

	function reconcileSingletonPlayback(): void {
		var audibleExternal = (root.externalActiveStreams ?? []).filter(n => !!root.audibleExternalStreamIds[n.id]);
		var result = AudioModel.reconcileSingletonPlayback(
			root.singletonState,
			root.mprisPlayers,
			audibleExternal,
			Date.now(),
			!root.singletonReady || !Prefs.values.autoPauseMedia,
			Panels.locked
		);
		root.singletonState = result.nextState;
		for (var i = 0; i < result.toPause.length; i++) {
			var p = result.toPause[i];
			if (p && p.canPause && p.isPlaying)
				p.pause();
		}
	}

	function reconcilePlaybackOsd(): void {
		var result = AudioModel.detectPlaybackOsdStart(
			root.playbackOsdState,
			root.mprisPlayers,
			Date.now(),
			!root.singletonReady,
			Panels.locked
		);
		root.playbackOsdState = result.nextState;
		if (result.player) {
			mediaStartOsdTimer.dbusName = result.player.dbusName;
			mediaStartOsdTimer.restart();
		}
	}

	Connections {
		target: Panels
		function onLockedChanged() {
			if (Panels.locked) {
				mediaOsdDelay.stop();
				mediaStartOsdTimer.stop();
				root.reconcileSingletonPlayback();
				root.reconcilePlaybackOsd();
			}
		}
		function onRelock() {
			mediaOsdDelay.stop();
			mediaStartOsdTimer.stop();
			root.reconcileSingletonPlayback();
			root.reconcilePlaybackOsd();
		}
	}

	// Seed already-playing media while D-Bus/PipeWire finish initial discovery on startup/reload.
	Timer {
		id: singletonStartupTimer
		interval: 1000
		running: true
		onTriggered: {
			root.singletonReady = true;
			root.reconcileSingletonPlayback();
			root.reconcilePlaybackOsd();
		}
	}

	// Playback streams truly producing sound right now: combines PipeWire Active links with
	// live sink peak detection and MPRIS state so pausing clears the bar in ~280 ms while
	// multi-tab playback stays live even when Chromium's single MPRIS player reports Paused.
	readonly property var playingStreams: {
		var anyMprisPlaying = mprisPlayers.some(p => p.isPlaying);
		return linkActiveStreams.filter(n => {
			var p = mprisFor(n);
			if (root.muted)
				return p ? p.isPlaying : false;
			if (root.sinkAudible) {
				if (p && !p.isPlaying && anyMprisPlaying && streamPeers(n).length === 1)
					return false;
				return true;
			}
			return p ? p.isPlaying : false;
		});
	}
	readonly property bool playing: (playingStreams ?? []).length > 0

	// Mini icons for every actively playing stream (up to 3) so concurrent sources show multiple icons.
	readonly property var playingIcons: playingStreams.slice(0, 3).map(s => ({
		id: s.id,
		icon: streamIcon(s)
	}))

	function _findDesktopIcon(ids: var, name: string): string {
		var lowerName = String(name || "").toLowerCase();
		var needles = ids.map(s => String(s || "").toLowerCase()).filter(s => s !== "");
		var entry = (DesktopEntries.applications.values ?? []).find(e => {
			var eid = (e.id || "").toLowerCase();
			var ename = (e.name || "").toLowerCase();
			return needles.some(n => eid === n || eid.endsWith("." + n))
				|| (lowerName !== "" && (ename === lowerName || eid === lowerName || eid.endsWith("." + lowerName)));
		});
		return entry?.icon ? Commands.iconSource(entry.icon) : "";
	}

	function _findSpecialFor(app: string, bin: string, desktop: string): var {
		var a = String(app || "").toLowerCase();
		var b = String(bin || "").toLowerCase();
		var d = String(desktop || "").toLowerCase().replace(/\.desktop$/, "");
		return Prefs.specials.find(s => {
			var n = String(s.name || "").toLowerCase();
			var t = String(s.title || "").toLowerCase();
			var p = String(s.player || "").toLowerCase();
			var sd = String(s.desktop || "").toLowerCase().replace(/\.desktop$/, "");
			return (sd !== "" && d !== "" && d === sd)
				|| (p !== "" && ((a !== "" && a.includes(p)) || (b !== "" && b.includes(p)) || (d !== "" && d.includes(p))))
				|| (t !== "" && t === a)
				|| (n !== "" && ((a !== "" && a === n) || (b !== "" && b === n)));
		}) ?? null;
	}

	function playerIcon(player: var): string {
		if (!player)
			return "";
		var icon = _findDesktopIcon([player.desktopEntry], player.identity);
		if (icon !== "")
			return icon;
		var sp = _findSpecialFor(player.identity, "", player.desktopEntry);
		return sp?.appIcon ? Commands.iconSource(sp.appIcon) : "";
	}

	// Sibling streams belonging to the same app (handles multi-tab browsers & helper PIDs).
	function streamPeers(node: var): var {
		if (!node)
			return [];
		var app = streamTitle(node).toLowerCase();
		return root.streams.filter(s => streamTitle(s).toLowerCase() === app);
	}

	function isStreamPlaying(node: var): bool {
		return !!node && playingStreams.some(s => s.id === node.id);
	}

	function togglePrimaryPlayback(): void {
		if (Panels.locked)
			return;
		var p = mprisPlayers.find(x => x.isPlaying)
			?? playingStreams.map(s => mprisFor(s)).find(Boolean)
			?? mprisPlayers[0]
			?? null;
		if (p && p.canTogglePlaying)
			p.togglePlaying();
		else
			toggleMute();
	}

	CommandRunner {
		id: mprisPidRunner
		mode: "replace"
	}

	function focusStream(node: var): void {
		if (!node)
			return;
		var props = node.properties ?? ({});
		var bin = String(props["application.process.binary"] || "");
		var app = streamTitle(node);
		var sp = _findSpecialFor(app, bin, "");
		if (sp) {
			Hypr.showSpecial(sp.name);
			return;
		}
		var pid = String(props["application.process.id"] || "").trim();
		var title = mprisFor(node)?.trackTitle || streamSubtitle(node);
		if (/^\d+$/.test(pid) && pid !== "0")
			Hypr.focusPid(pid, title);
		else
			Hypr.focusApp(bin !== "" ? bin : app, title);
	}

	function focusPlayer(player: var): void {
		if (!player)
			return;
		var sp = _findSpecialFor(player.identity, "", player.desktopEntry);
		if (sp) {
			Hypr.showSpecial(sp.name);
			return;
		}
		if (!player.dbusName)
			return;
		var title = String(player.trackTitle || "");
		mprisPidRunner.run([
			"busctl", "--user", "call",
			"org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
			"GetConnectionUnixProcessID", "s", String(player.dbusName),
		], {
			done: (code, out) => {
				var m = code === 0 && out.match(/\b(\d+)\b/);
				if (m)
					Hypr.focusPid(m[1], title);
			},
		});
	}

	function streamTitle(node: var): string {
		var props = node?.properties ?? ({});
		return String(props["application.name"] || node?.nickname || node?.description || node?.name || "App");
	}

	function mprisFor(node: var): var {
		return AudioModel.findMprisForStream(node, mprisPlayers);
	}

	function streamSubtitle(node: var): string {
		var props = node?.properties ?? ({});
		var media = String(props["media.name"] || "").trim();
		var title = streamTitle(node);
		if (media !== ""
			&& media.toLowerCase() !== title.toLowerCase()
			&& !/^(playback|audiostream|audio-stream|alsa plug-in.*)$/i.test(media))
			return media;
		// Multiple generic streams from the same browser/app (e.g. 2 YouTube tabs): don't lie
		// by copying Chromium's single MPRIS title onto every tab — label each tab distinctly.
		var peers = streamPeers(node);
		if (peers.length > 1) {
			var idx = peers.findIndex(s => s.id === node.id);
			var bin = String(props["application.process.binary"] || "").toLowerCase();
			var browser = /chrom|helium|firefox|zen|brave|vivaldi|opera|edge|epiphany/i.test(title + " " + bin);
			return (browser ? "Tab " : "Stream ") + (idx >= 0 ? idx + 1 : 1);
		}
		var player = mprisFor(node);
		if (!player)
			return "";
		var track = String(player.trackTitle || "").trim();
		var artist = String(player.trackArtist || "").trim();
		if (track === "")
			return "";
		return artist !== "" && !track.toLowerCase().includes(artist.toLowerCase()) ? artist + " – " + track : track;
	}

	function streamIcon(node: var): string {
		var props = node?.properties ?? ({});
		var iconName = String(props["application.icon-name"] || "").trim();
		if (iconName !== "") {
			var resolved = Quickshell.iconPath(iconName, true);
			if (resolved !== "")
				return resolved;
		}
		return _findDesktopIcon([props["application.process.binary"], mprisFor(node)?.desktopEntry], streamTitle(node));
	}

	function streamVolume(node: var): int {
		return Math.round(Math.min(1, node?.audio?.volume ?? 0) * 100);
	}

	function setStreamVolume(node: var, percent: real): void {
		if (node?.audio)
			node.audio.volume = _clampVol(percent);
	}

	function toggleStreamMute(node: var): void {
		if (node?.audio)
			node.audio.muted = !node.audio.muted;
	}

	// PipeWire port availability & universal icon metadata (active port type, form-factor, USB UAC).
	property var deviceMeta: ({})
	readonly property string deviceNodesKey: (Pipewire.nodes.values ?? [])
		.filter(n => n.audio && !n.isStream && n.name !== "record_mix")
		.map(n => n.id + ":" + n.name)
		.sort()
		.join("|")

	onDeviceNodesKeyChanged: {
		if (deviceNodesKey !== "")
			deviceMetaTimer.restart();
	}
	Component.onCompleted: refreshDevices()

	function refreshDevices(): void {
		deviceMetaProc.runJson(["python3", Quickshell.env("HOME") + "/.local/lib/dotfiles/audio-devices.py"], {
			onOk: parsed => {
				if (parsed && typeof parsed === "object" && !Array.isArray(parsed))
					root.deviceMeta = parsed;
			}
		});
	}

	Timer {
		id: deviceMetaTimer
		interval: 150
		onTriggered: root.refreshDevices()
	}

	CommandRunner {
		id: deviceMetaProc
		mode: "replace"
	}

	// Track MPRIS playback transitions so MRU ordering and singleton playback stay accurate
	// even while Sound is closed.
	Variants {
		model: Mpris.players.values

		QtObject {
			required property var modelData
			readonly property bool playing: modelData?.isPlaying ?? false
			onPlayingChanged: {
				if (modelData?.dbusName)
					root.touchPlayer(modelData.dbusName);
				root.reconcileSingletonPlayback();
				root.reconcilePlaybackOsd();
			}
			Component.onCompleted: {
				if (modelData?.isPlaying && modelData?.dbusName)
					root.touchPlayer(modelData.dbusName);
				root.reconcileSingletonPlayback();
				root.reconcilePlaybackOsd();
			}
		}
	}

	// What can be chosen: { label, value, icon }. Hides unplugged ports unless currently selected,
	// and hides raw sources wrapped behind an active echo-cancel virtual source.
	function devices(sinks: bool): var {
		var currentId = sinks ? root.sink?.id : root.source?.id;
		return AudioModel.visibleDevices(
			Pipewire.nodes.values ?? [],
			sinks ? [] : (Pipewire.links.values ?? []),
			root.deviceMeta,
			sinks,
			currentId ?? -1
		);
	}

	PwObjectTracker {
		objects: [root.sink, root.source].concat(root.trackedStreams ?? [], root.trackedStreamLinks ?? [], root.micCaptureNodes ?? []).filter(n => n)
	}

	component StreamPeakWatcher: QtObject {
		id: w
		required property PwNode modelData
		property int qualifyMs: 0
		property int silenceMs: 0
		property bool active: false
		signal becameAudible(int streamId)
		signal becameSilent(int streamId)

		readonly property int streamId: modelData?.id ?? -1
		readonly property bool canPeak: AudioModel.supportsStereoPeak(modelData, PwAudioChannel.FrontLeft, PwAudioChannel.FrontRight)
		readonly property bool mono: !canPeak && streamId >= 0 && (modelData?.ready ?? false)
		readonly property bool loud: peakMonitor.peak > AudioModel.AUDIBLE_PEAK_THRESHOLD

		function _onAudible(): void {
			silenceTimer.stop();
			if (qualifyMs > 0) {
				if (!qualifyTimer.running)
					qualifyTimer.start();
			} else if (streamId >= 0) {
				becameAudible(streamId);
			}
		}

		onMonoChanged: if (mono) _onAudible()
		Component.onCompleted: if (mono) _onAudible()

		readonly property PwNodePeakMonitor peakMonitor: PwNodePeakMonitor {
			node: w.modelData
			enabled: w.canPeak
			onPeakChanged: {
				if (w.loud)
					w._onAudible();
				else if ((w.qualifyMs > 0 ? w.qualifyTimer.running : w.active) && !w.silenceTimer.running)
					w.silenceTimer.start();
			}
		}

		readonly property Timer qualifyTimer: Timer {
			interval: Math.max(1, w.qualifyMs)
			onTriggered: {
				if (w.streamId >= 0 && (w.mono || w.loud))
					w.becameAudible(w.streamId);
			}
		}

		readonly property Timer silenceTimer: Timer {
			interval: Math.max(1, w.silenceMs)
			onTriggered: {
				if (w.mono || w.loud)
					return;
				if (w.qualifyMs > 0)
					w.qualifyTimer.stop();
				else
					w.becameSilent(w.streamId);
			}
		}
	}

	// Monitor only unqualified active-link streams until they either sustain audible audio for
	// QUALIFY_MS (and get promoted to root.streams) or go silent/corked (notification chime).
	Variants {
		model: root.candidateStreams
		StreamPeakWatcher {
			qualifyMs: AudioModel.QUALIFY_MS
			silenceMs: AudioModel.SILENCE_GRACE_MS
			onBecameAudible: id => root.markStreamQualified(id)
		}
	}

	// Monitor non-MPRIS qualified active streams so genuinely audible non-MPRIS media/games
	// pause playing MPRIS players without false pauses from silent lingering Active links.
	Variants {
		model: root.externalActiveStreams
		StreamPeakWatcher {
			silenceMs: AudioModel.EXTERNAL_SILENCE_MS
			active: !!root.audibleExternalStreamIds[streamId]
			onBecameAudible: id => root.setExternalStreamAudible(id, true)
			onBecameSilent: id => root.setExternalStreamAudible(id, false)
		}
	}

	// A stream of its own on the source: active while dictating or while Sound is open (for the live mic meter).
	PwNodePeakMonitor {
		id: micPeak
		node: root.source
		enabled: root.sourceCanPeak && (Modes.dictation === "recording" || (Panels.active === "actions" && Panels.mode === "sound" && !root.inputMuted))
		onPeakChanged: root.syncMicLevel()
		onEnabledChanged: root.syncMicLevel()
	}

	// Sink monitor: enabled while any non-system link is Active and unmuted.
	// Drives both the bar's green equalizer and fast ~280 ms silence/pause detection.
	CommandRunner {
		id: spectrumProc
		stream: true
		active: !Modes.inSandbox && Prefs.values.barAudio && root.playing && !root.muted
		command: [
			"setpriv", "--pdeathsig", "TERM",
			"python3", Quickshell.env("HOME") + "/.local/lib/dotfiles/audio-spectrum.py"
		]
		onActiveRunningChanged: isRunning => {
			if (!isRunning) {
				root.spectrumActive = false;
				root.spectrum = [0, 0, 0, 0, 0, 0, 0, 0, 0];
			}
		}
		onLineRead: line => {
			var parts = line.trim().split(/\s+/);
			if (parts.length !== 9)
				return;
			var bands = [];
			for (var i = 0; i < 9; i++) {
				var v = Number(parts[i]);
				bands.push(isFinite(v) ? Math.max(0, Math.min(1, v)) : 0);
			}
			root.spectrum = bands;
			root.spectrumActive = true;
		}
	}

	PwNodePeakMonitor {
		id: sinkPeak
		node: root.sink
		enabled: root.sinkCanPeak && (root.linkActiveStreams ?? []).length > 0 && !root.muted
		onEnabledChanged: root.syncOutputLevel()
		onPeakChanged: {
			root.syncOutputLevel();
			if (peak > 0.002) {
				root.sinkAudible = true;
				silenceHold.restart();
			} else if (root.sinkAudible && !silenceHold.running) {
				silenceHold.restart();
			}
		}
	}

	onLinkActiveStreamsChanged: {
		if (linkActiveStreams.length === 0 || root.muted) {
			silenceHold.stop();
			sinkAudible = false;
		} else if (!root.sinkCanPeak || sinkPeak.peak > 0.002) {
			sinkAudible = true;
			if (root.sinkCanPeak)
				silenceHold.restart();
		}
	}

	Timer {
		id: silenceHold
		interval: 280
		onTriggered: {
			if (root.sinkCanPeak && sinkPeak.peak <= 0.002)
				root.sinkAudible = false;
		}
	}

	// One click once a drag settles; the keys click each step via step().
	Timer {
		id: volumeSound
		interval: 120
		onTriggered: root.playClick()
	}

	function mediaLabelFor(player: var): string {
		if (!player)
			return "";
		var title = String(player.trackTitle || "").trim();
		if (title !== "")
			return title;
		return String(player.identity || "").trim();
	}

	readonly property var _mediaOps: ({
		"play-pause": { ok: p => p.canTogglePlaying, run: p => p.togglePlaying(), label: p => p.isPlaying ? "pause" : "play" },
		play: { ok: p => !p.isPlaying && p.canPlay, run: p => p.play() },
		pause: { ok: p => p.isPlaying && p.canPause, run: p => p.pause() },
		next: { ok: p => p.canGoNext, run: p => p.next(), delayed: true },
		previous: { ok: p => p.canGoPrevious, run: p => p.previous(), delayed: true }
	})

	function mediaControl(action: string, value): var {
		var norm = AudioModel.normalizeMediaAction(action);
		if (norm === "")
			return { error: "unknown media action: " + action };
		if (!AudioModel.canRunMediaAction(norm, Panels.locked)) {
			mediaOsdDelay.stop();
			mediaStartOsdTimer.stop();
			return { error: "media playback is blocked while shell is locked" };
		}
		var players = mprisPlayers;
		var p = norm === "pause" ? (players.find(x => x.isPlaying) ?? null) : (players[0] ?? null);
		if (norm === "seek") {
			if (!p)
				return { error: "no active media player" };
			if (!p.canSeek)
				return { error: "player does not support seeking" };
			var rawSec = String(value ?? "").trim();
			var sec = parseFloat(rawSec);
			if (isNaN(sec))
				return { error: "invalid seek seconds: " + value };
			var dest = (rawSec.startsWith("+") || rawSec.startsWith("-")) ? ((p.position || 0) + sec) : sec;
			var maxLen = p.length || 0;
			p.position = maxLen > 0 ? Math.max(0, Math.min(maxLen, dest)) : Math.max(0, dest);
			return { data: { identity: String(p.identity ?? ""), position: Math.round(p.position || 0), length: Math.round(maxLen) } };
		}
		var op = _mediaOps[norm];
		if (p && op && op.ok(p)) {
			var shownAction = op.label ? op.label(p) : norm;
			if (shownAction !== "pause")
				playbackOsdState = AudioModel.noteManualMediaControl(playbackOsdState, p.dbusName, Date.now());
			mediaStartOsdTimer.stop();
			op.run(p);
			touchPlayer(p.dbusName);
			if (op.delayed) {
				mediaOsdDelay.action = shownAction;
				mediaOsdDelay.dbusName = p.dbusName;
				mediaOsdDelay.restart();
			} else {
				mediaOsdDelay.stop();
				mediaTriggered(shownAction, mediaLabelFor(p));
			}
		}
		return { data: { action: norm } };
	}

	// Brief settle after Next/Prev so MPRIS reports the new track title in the OSD.
	Timer {
		id: mediaOsdDelay
		property string action: ""
		property string dbusName: ""
		interval: 180
		onTriggered: {
			if (Panels.locked)
				return;
			var p = root.mprisPlayers.find(x => x.dbusName === dbusName) ?? root.mprisPlayers[0] ?? null;
			root.mediaTriggered(action, root.mediaLabelFor(p));
		}
	}

	// Brief settle when playback starts outside media keys (e.g. browser/Spotify click) so
	// trackTitle populates and sub-180 ms autoplay blips drop before showing Media OSD.
	Timer {
		id: mediaStartOsdTimer
		property string dbusName: ""
		interval: 180
		onTriggered: {
			if (Panels.locked || mediaOsdDelay.running)
				return;
			var p = root.mprisPlayers.find(x => x.dbusName === dbusName && x.isPlaying) ?? null;
			if (p)
				root.mediaTriggered("play", root.mediaLabelFor(p));
		}
	}

	// What the media keys press (binds.lua): zero process forks on repeat.
	Variants {
		model: [
			{ name: "volume-up", delta: 2 },
			{ name: "volume-down", delta: -2 },
			{ name: "volume-up-fine", delta: 1 },
			{ name: "volume-down-fine", delta: -1 },
			{ name: "volume-mute", mute: "sink" },
			{ name: "mic-mute", mute: "source" },
			{ name: "media-play-pause", media: "play-pause" },
			{ name: "media-play", media: "play" },
			{ name: "media-pause", media: "pause" },
			{ name: "media-next", media: "next" },
			{ name: "media-prev", media: "previous" }
		]

		GlobalShortcut {
			required property var modelData
			appid: "shell"
			name: modelData.name
			onPressed: {
				if (modelData.media) {
					root.mediaControl(modelData.media);
				} else if (modelData.mute === "sink") {
					root.toggleMute();
				} else if (modelData.mute === "source") {
					root.toggleInputMute();
					root.playClick();
				} else {
					root.step(modelData.delta);
				}
			}
		}
	}
}
