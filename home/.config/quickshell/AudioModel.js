.pragma library

// Pure stream classification & sustained-audio qualification rules for Audio.qml.
// Separates real media/games/calls from transient app notification sounds (e.g. Electron/Chromium
// chimes played without media.role="notification" that linger corked or silent in PipeWire).

/**
 * @typedef {Object} PipeWireNode
 * @property {number} id
 * @property {string} name
 * @property {boolean} [ready]
 * @property {{ channels?: number[] } | null} [audio]
 * @property {boolean} [isStream]
 * @property {boolean} [isSink]
 * @property {Record<string, string | undefined>} [properties]
 * @property {string} [nickname]
 * @property {string} [description]
 */

/**
 * @typedef {Object} PipeWireLink
 * @property {PipeWireNode | null} [source]
 * @property {PipeWireNode | null} [target]
 */

/**
 * @typedef {Object} MicLinkGroup
 * @property {PipeWireNode | null} [target]
 */

/**
 * @typedef {Object} MicKeys
 * @property {Record<string, boolean>} pids
 * @property {Record<string, boolean>} names
 */

/**
 * @typedef {Object} MprisPlayer
 * @property {string} dbusName
 * @property {string} [identity]
 * @property {string} [desktopEntry]
 * @property {boolean} [isPlaying]
 * @property {boolean} [canPause]
 * @property {string} [trackTitle]
 */

/**
 * @typedef {Object} SingletonState
 * @property {boolean} initialized
 * @property {Record<string, boolean>} playingMpris
 * @property {Record<string, boolean>} playingExternalStreams
 * @property {Record<string, number>} pausedAt
 */

/**
 * @typedef {Object} PlaybackOsdState
 * @property {boolean} initialized
 * @property {Record<string, boolean>} playingByDbus
 * @property {Record<string, { atMs: number, title: string }>} pausedAtByDbus
 * @property {Record<string, number>} manualAtByDbus
 */

/**
 * @typedef {Object} DeviceMetaEntry
 * @property {string} [icon]
 * @property {boolean} [available]
 * @property {string} [wrappedBy]
 */

/**
 * @typedef {Object} VisibleDevice
 * @property {string} label
 * @property {number} value
 * @property {string} icon
 */

/** @type {Record<string, boolean>} */
var IGNORED_ROLES = { event: true, notification: true, alert: true, test: true, accessibility: true };
/** @type {Record<string, boolean>} */
var MEDIA_ROLES = { music: true, video: true, movie: true, game: true, communication: true, phone: true, production: true };

var IGNORED_NAME_RE = /^(pw-play|canberra|libcanberra|quickshell|record_mix|paplay|aplay|speech-dispatcher|spd-say|espeak|orca)|loopback/i;
var IGNORED_MEDIA_NAME_RE = /^(notification|alert|event|bell|chime|ding|ring|sound[- ]?effect|ui[- ]?sound|system[- ]?sound)\b/i;
var MIC_IGNORED_RE = /^pw-record$|^quickshell|^echo[-_]cancel|^effect_input\.|loopback/i;
var ECHO_CANCEL_NAME_RE = /^echo[-_]cancel/i;
var ECHO_CANCEL_CAPTURE_RE = /^echo[-_]cancel[_-]?capture/i;

var DEVICE_ALSA_PREFIX_RE = /^alsa_(?:output|input)\./i;
var DEVICE_PCI_ADDR_RE = /\b(?:pci-)?[0-9a-f]{4}[_:][0-9a-f]{2}[_:][0-9a-f]{2}\.[0-9a-f]\b\.?/ig;
var DEVICE_PCI_META_RE = /\s*\((?:rev\s+[0-9a-f]+|models?\s+[^)]+)\)/ig;
var DEVICE_FAMILY_RE = /^Family\s+[0-9a-f]+h(?:\/[0-9a-f]+h)*\s+/i;
var DEVICE_CONTROLLER_RE = /\b(?:(?:High Definition|HD|HDMI\/DP|Smart Sound Technology)\s+)?Audio\s+Controller\b|\bHD[- ]Audio\s+Generic\b/ig;
var DEVICE_PROFILE_RE = /\b(?:Analog|Digital)\s+(?:Stereo|Mono|Surround(?:\s+\d+\.\d+)?)\b|\b(?:Pro Audio|(?:Mono|Stereo)\s+Fallback)\b/ig;
var DEVICE_ALSA_SUFFIX_RE = /^(.+?)\.(?:analog|digital|mono|stereo|hdmi|iec958|surround|pro)[a-z0-9_-]*$/i;

// Per-stream cube-root peak threshold (~-78 dB linear) to ignore silent WebAudio contexts and
// faint chime decay tails, continuous audible hold before admitting unlabeled non-MPRIS streams,
// and short silence grace bridging natural pauses between spoken words or musical beats.
var AUDIBLE_PEAK_THRESHOLD = 0.05;
var QUALIFY_MS = 2200;
var SILENCE_GRACE_MS = 350;
// Dedupe window while a paused player still reports Playing so rapid state bursts do not send
// duplicate pauses, and continuous silence before an active non-MPRIS stream (e.g. a paused game
// keeping its PipeWire link Active) resets as stopped.
var SINGLETON_PAUSE_COOLDOWN_MS = 1000;
var EXTERNAL_SILENCE_MS = 2500;
// Suppress automatic playback-start OSD right after a manual media key/CLI action on the same
// player (avoids a duplicate OSD from the D-Bus Playing echo) and ignore brief seek/buffer blips.
var MEDIA_OSD_MANUAL_SUPPRESS_MS = 1000;
var MEDIA_OSD_BRIEF_PAUSE_MS = 500;

/**
 * @param {PipeWireNode | null | undefined} node
 * @returns {Record<string, string | undefined>}
 */
function streamProps(node) {
	return (node && node.properties) ? node.properties : ({});
}

// Quickshell's PwNodePeakMonitor captures stereo (FrontLeft, FrontRight) and floods
// quickshell.service.pipewire.peak errors on every buffer when a node lacks those channels
// (e.g. Mono USB-C dock mics, mono streams, or Bluetooth HFP headsets).
/**
 * @param {PipeWireNode | null | undefined} node
 * @param {number} frontLeft
 * @param {number} frontRight
 * @returns {boolean}
 */
function supportsStereoPeak(node, frontLeft, frontRight) {
	if (!node || !node.ready || !node.audio)
		return false;
	var ch = node.audio.channels;
	if (!ch || typeof ch.length !== "number" || ch.length < 2)
		return false;
	var hasLeft = false;
	var hasRight = false;
	for (var i = 0; i < ch.length; i++) {
		if (ch[i] === frontLeft)
			hasLeft = true;
		else if (ch[i] === frontRight)
			hasRight = true;
	}
	return hasLeft && hasRight;
}

// Constant-property pre-filter for PwObjectTracker: reads only immutable registry fields
// (audio, isStream, isSink, name) so binding/unbinding never feeds back into the tracked set.
/**
 * @param {PipeWireNode | null | undefined} node
 * @returns {boolean}
 */
function isTrackablePlaybackStream(node) {
	if (!node || !node.audio || !node.isStream || !node.isSink)
		return false;
	return !IGNORED_NAME_RE.test(String(node.name || ""));
}

// Streams excluded unconditionally: system/UI sound players, recording loopbacks, and explicit
// event/notification/alert/test roles.
/**
 * @param {PipeWireNode | null | undefined} node
 * @returns {boolean}
 */
function isHardIgnored(node) {
	if (!isTrackablePlaybackStream(node))
		return true;
	var props = streamProps(node);
	var app = String(props["application.name"] || "");
	var bin = String(props["application.process.binary"] || "");
	var role = String(props["media.role"] || "").toLowerCase();
	var mediaName = String(props["media.name"] || "").trim();
	if (IGNORED_ROLES[role])
		return true;
	if (mediaName !== "" && IGNORED_MEDIA_NAME_RE.test(mediaName))
		return true;
	return IGNORED_NAME_RE.test(app) || IGNORED_NAME_RE.test(bin);
}

// Explicit media/game/call role set by the app or WirePlumber.
/**
 * @param {PipeWireNode | null | undefined} node
 * @returns {boolean}
 */
function hasIntrinsicMediaRole(node) {
	var role = String(streamProps(node)["media.role"] || "").toLowerCase();
	return !!MEDIA_ROLES[role];
}

// True when a playback stream is linked to a real output sink (not a capture/monitor stream such
// as record_mix or Quickshell's own PwNodePeakMonitor).
/**
 * @param {PipeWireLink | null | undefined} link
 * @param {Record<number, boolean>} streamIds
 * @returns {boolean}
 */
function isRealSinkLink(link, streamIds) {
	if (!link || !link.source || !streamIds[link.source.id])
		return false;
	var target = link.target;
	return !!(target && target.isSink && !target.isStream && target.name !== "record_mix");
}

/**
 * @param {PipeWireNode | null | undefined} node
 * @returns {{ pid: string, app: string, bin: string }}
 */
function streamIdentity(node) {
	var props = streamProps(node);
	return {
		pid: String(props["application.process.id"] || "").trim(),
		app: String(props["application.name"] || "").trim().toLowerCase(),
		bin: String(props["application.process.binary"] || "").trim().toLowerCase()
	};
}

// Active non-system microphone capture stream nodes (voice calls).
/**
 * @param {(MicLinkGroup | null | undefined)[] | null | undefined} linkGroups
 * @returns {PipeWireNode[]}
 */
function micCaptureNodes(linkGroups) {
	return (linkGroups || []).map(g => g ? g.target : null)
		.filter(/** @returns {t is PipeWireNode} */ t => !!(t && t.isStream && !MIC_IGNORED_RE.test(String(t.name || ""))));
}

// Builds a lookup of active non-system microphone capture apps (PIDs and normalized app/binary
// names) so voice-call playback streams qualify immediately even before anyone speaks.
/**
 * @param {(PipeWireNode | null | undefined)[] | null | undefined} nodes
 * @returns {MicKeys}
 */
function collectMicKeys(nodes) {
	/** @type {Record<string, boolean>} */
	var pids = {};
	/** @type {Record<string, boolean>} */
	var names = {};
	for (var i = 0; i < (nodes || []).length; i++) {
		var node = (nodes || [])[i];
		if (!node)
			continue;
		var id = streamIdentity(node);
		if (id.pid !== "")
			pids[id.pid] = true;
		if (id.app !== "")
			names[id.app] = true;
		if (id.bin !== "")
			names[id.bin] = true;
	}
	return { pids: pids, names: names };
}

/**
 * @param {PipeWireNode | null | undefined} node
 * @param {MicKeys | null | undefined} micKeys
 * @returns {boolean}
 */
function matchesMicKeys(node, micKeys) {
	if (!node || !micKeys)
		return false;
	var id = streamIdentity(node);
	return (id.pid !== "" && !!micKeys.pids[id.pid])
		|| (id.app !== "" && !!micKeys.names[id.app])
		|| (id.bin !== "" && !!micKeys.names[id.bin]);
}

// True when a ready, non-ignored playback stream should be surfaced in Sound & Bar:
// either it carries an explicit media/game/call role, matches an active MPRIS player, belongs to
// an app actively capturing the microphone (call), or has proven sustained audible playback.
/**
 * @param {PipeWireNode | null | undefined} node
 * @param {boolean} hasMpris
 * @param {MicKeys | null | undefined} micKeys
 * @param {Record<number, boolean> | null | undefined} qualifiedIds
 * @returns {boolean}
 */
function isQualifiedStream(node, hasMpris, micKeys, qualifiedIds) {
	if (!node || !node.ready || isHardIgnored(node))
		return false;
	return !!(qualifiedIds && qualifiedIds[node.id])
		|| hasIntrinsicMediaRole(node)
		|| !!hasMpris
		|| matchesMicKeys(node, micKeys);
}

// Keeps only qualified IDs whose PipeWire node still exists, avoiding stale entries if PipeWire
// later recycles a node ID.
/**
 * @param {Record<string, boolean> | Record<number, boolean> | null | undefined} qualifiedIds
 * @param {(PipeWireNode | null | undefined)[] | null | undefined} liveNodes
 * @returns {Record<string, boolean> | null}
 */
function pruneQualifiedIds(qualifiedIds, liveNodes) {
	/** @type {Record<string, boolean>} */
	var live = {};
	for (const n of (liveNodes || [])) {
		if (n)
			live[n.id] = true;
	}
	/** @type {Record<string, boolean>} */
	var next = {};
	var changed = false;
	for (const k of Object.keys(qualifiedIds || {})) {
		if (live[k])
			next[k] = true;
		else
			changed = true;
	}
	return changed ? next : null;
}

// Excludes playerctld proxies and system/accessibility utilities from MPRIS lists and
// singleton playback enforcement.
/**
 * @param {MprisPlayer | null | undefined} player
 * @returns {boolean}
 */
function isIgnoredMprisPlayer(player) {
	if (!player)
		return true;
	var dbusName = String(player.dbusName || "").trim();
	if (dbusName === "" || dbusName.endsWith(".playerctld"))
		return true;
	var identity = String(player.identity || "").trim();
	var desktopEntry = String(player.desktopEntry || "").trim();
	var service = dbusName.replace(/^org\.mpris\.MediaPlayer2\./i, "");
	return (identity !== "" && IGNORED_NAME_RE.test(identity))
		|| (desktopEntry !== "" && IGNORED_NAME_RE.test(desktopEntry))
		|| IGNORED_NAME_RE.test(service);
}

/**
 * @param {PipeWireNode | null | undefined} node
 * @returns {string}
 */
function streamRawTitle(node) {
	var props = streamProps(node);
	return String(props["application.name"] || (node && (node.nickname || node.description || node.name)) || "").trim();
}

/**
 * @param {string} a
 * @param {string} b
 * @returns {number}
 */
function compareText(a, b) {
	return a.toLowerCase().localeCompare(b.toLowerCase()) || a.localeCompare(b);
}

// Sorts playback streams strictly by stable app identity (title, then immutable PipeWire node ID)
// so live playback, mute, or recency changes never shift rows in the Sound pane.
/**
 * @param {(PipeWireNode | null | undefined)[] | null | undefined} streams
 * @returns {PipeWireNode[]}
 */
function sortStreams(streams) {
	return (streams || []).filter(/** @returns {n is PipeWireNode} */ n => !!n).sort((a, b) =>
		compareText(streamRawTitle(a) || "App", streamRawTitle(b) || "App")
		|| ((a.id || 0) - (b.id || 0))
	);
}

// Sorts MPRIS players strictly by stable identity (name, then D-Bus name) so player tabs never
// reorder on click, play, pause, or recency changes.
/**
 * @param {(MprisPlayer | null | undefined)[] | null | undefined} players
 * @returns {MprisPlayer[]}
 */
function sortPlayers(players) {
	return (players || []).filter(/** @returns {p is MprisPlayer} */ p => !!p).sort((a, b) =>
		compareText(String(a.identity || a.dbusName || "").trim(), String(b.identity || b.dbusName || "").trim())
		|| compareText(String(a.dbusName || ""), String(b.dbusName || ""))
	);
}

// Picks the primary player target (playing first, then MRU) for media keys and initial Sound
// selection without mutating display order.
/**
 * @param {(MprisPlayer | null | undefined)[] | null | undefined} players
 * @param {Record<string, number> | null | undefined} lastActive
 * @returns {MprisPlayer | null}
 */
function primaryMprisPlayer(players, lastActive) {
	var list = sortPlayers(players);
	if (list.length === 0)
		return null;
	var recency = lastActive || {};
	var best = list[0];
	for (var i = 1; i < list.length; i++) {
		var cand = list[i];
		var playingDiff = (cand.isPlaying ? 1 : 0) - (best.isPlaying ? 1 : 0);
		if (playingDiff > 0 || (playingDiff === 0 && (recency[cand.dbusName] || 0) > (recency[best.dbusName] || 0)))
			best = cand;
	}
	return best;
}

/**
 * @param {PipeWireNode | null | undefined} node
 * @param {MprisPlayer | null | undefined} player
 * @returns {boolean}
 */
function streamMatchesPlayer(node, player) {
	if (!node || !player)
		return false;
	var ident = streamIdentity(node);
	var dbusName = String(player.dbusName || "");
	if (ident.pid !== "" && dbusName.endsWith(".instance" + ident.pid))
		return true;
	var title = streamRawTitle(node).toLowerCase();
	var id = String(player.identity || "").trim().toLowerCase();
	var de = String(player.desktopEntry || "").trim().toLowerCase().replace(/\.desktop$/, "");
	if (title !== "" && id !== "" && (id === title || title.includes(id) || id.includes(title)))
		return true;
	if (ident.bin !== "" && de !== "" && (de === ident.bin || de.includes(ident.bin) || ident.bin.includes(de)))
		return true;
	var service = dbusName.replace(/^org\.mpris\.MediaPlayer2\./i, "").replace(/\.instance\d+$/i, "").toLowerCase();
	return service !== "" && (service === ident.bin || service === title);
}

// Matches a PipeWire playback node to its MPRIS player, prioritizing exact PID instance matches.
/**
 * @param {PipeWireNode | null | undefined} node
 * @param {(MprisPlayer | null | undefined)[] | null | undefined} players
 * @returns {MprisPlayer | null}
 */
function findMprisForStream(node, players) {
	if (!node || !players || players.length === 0)
		return null;
	var pid = streamIdentity(node).pid;
	if (pid !== "") {
		var byPid = players.find(p => p && String(p.dbusName || "").endsWith(".instance" + pid));
		if (byPid)
			return byPid;
	}
	return players.find(p => streamMatchesPlayer(node, p)) || null;
}

/**
 * @returns {SingletonState}
 */
function createSingletonState() {
	return { initialized: false, playingMpris: {}, playingExternalStreams: {}, pausedAt: {} };
}

/**
 * @param {Record<string, number> | null | undefined} pausedAt
 * @param {Record<string, boolean>} prevPlayingMpris
 * @param {Record<string, boolean>} nextPlayingMpris
 * @param {number} nowMs
 * @returns {Record<string, number>}
 */
function prunePausedAt(pausedAt, prevPlayingMpris, nextPlayingMpris, nowMs) {
	/** @type {Record<string, number>} */
	var next = {};
	for (const dbus of Object.keys(pausedAt || {})) {
		var ts = (pausedAt || {})[dbus];
		// Clear as soon as the player stops so restarting it within the window pauses the other player.
		if (prevPlayingMpris[dbus] && nextPlayingMpris[dbus] && nowMs >= ts && nowMs - ts < SINGLETON_PAUSE_COOLDOWN_MS)
			next[dbus] = ts;
	}
	return next;
}

/** @type {Record<string, string>} */
var MEDIA_ACTIONS = {
	play: "play", pause: "pause", "play-pause": "play-pause", toggle: "play-pause",
	next: "next", prev: "previous", previous: "previous", seek: "seek"
};

/**
 * @param {string | null | undefined} action
 * @returns {string}
 */
function normalizeMediaAction(action) {
	var key = String(action || "").trim().toLowerCase();
	return MEDIA_ACTIONS[key] || "";
}

// While the session is locked, only pausing is permitted; play/toggle/next/previous/seek are
// blocked so nothing can start or resume playback behind the lock screen.
/**
 * @param {string | null | undefined} action
 * @param {boolean} locked
 * @returns {boolean}
 */
function canRunMediaAction(action, locked) {
	var norm = normalizeMediaAction(action);
	if (norm === "")
		return false;
	return !locked || norm === "pause";
}

// Enforces singleton media playback across MPRIS players and qualified non-MPRIS PipeWire streams,
// and pauses all playing real MPRIS players whenever the session is locked.
// On first call (or while seedOnly is true during unlocked startup discovery), records active
// playback without pausing anything. Thereafter, when a newcomer starts playing, returns the other
// already-playing pausable MPRIS players to pause while suppressing duplicate pauses until a slow
// player reports stopped.
/**
 * @param {SingletonState | null | undefined} state
 * @param {(MprisPlayer | null | undefined)[] | null | undefined} players
 * @param {(PipeWireNode | null | undefined)[] | null | undefined} externalStreams
 * @param {number} nowMs
 * @param {boolean} [seedOnly]
 * @param {boolean} [locked]
 * @returns {{ toPause: MprisPlayer[], nextState: SingletonState }}
 */
function reconcileSingletonPlayback(state, players, externalStreams, nowMs, seedOnly, locked) {
	var prev = state || createSingletonState();
	var prevPlayingMpris = prev.playingMpris || {};
	var now = typeof nowMs === "number" && isFinite(nowMs) ? nowMs : 0;
	/** @type {MprisPlayer[]} */
	var allPlayers = [];
	/** @type {MprisPlayer[]} */
	var playingPlayers = [];
	/** @type {Record<string, boolean>} */
	var nextPlayingMpris = {};

	for (var i = 0; i < (players || []).length; i++) {
		var player = (players || [])[i];
		if (!player || isIgnoredMprisPlayer(player))
			continue;
		allPlayers.push(player);
		if (player.isPlaying) {
			playingPlayers.push(player);
			nextPlayingMpris[player.dbusName] = true;
		}
	}

	/** @type {Record<string, boolean>} */
	var nextPlayingExternal = {};
	/** @type {string[]} */
	var newExternalIds = [];
	for (var s = 0; s < (externalStreams || []).length; s++) {
		var node = (externalStreams || [])[s];
		if (!node || isHardIgnored(node) || findMprisForStream(node, allPlayers) !== null)
			continue;
		var key = String(node.id);
		nextPlayingExternal[key] = true;
		if (!prev.playingExternalStreams[key])
			newExternalIds.push(key);
	}

	var nextPausedAt = prunePausedAt(prev.pausedAt, prevPlayingMpris, nextPlayingMpris, now);
	/**
	 * @param {MprisPlayer[]} toPause
	 * @returns {{ toPause: MprisPlayer[], nextState: SingletonState }}
	 */
	function finish(toPause) {
		return {
			toPause: toPause,
			nextState: {
				initialized: true,
				playingMpris: nextPlayingMpris,
				playingExternalStreams: nextPlayingExternal,
				pausedAt: nextPausedAt
			}
		};
	}
	/**
	 * @param {((p: MprisPlayer) => boolean) | null} pred
	 * @returns {MprisPlayer[]}
	 */
	function pauseMatching(pred) {
		/** @type {MprisPlayer[]} */
		var list = [];
		for (var k = 0; k < playingPlayers.length; k++) {
			var p = playingPlayers[k];
			if (p.canPause && nextPausedAt[p.dbusName] === undefined && (!pred || pred(p))) {
				list.push(p);
				nextPausedAt[p.dbusName] = now;
			}
		}
		return list;
	}

	if (locked)
		return finish(pauseMatching(null));
	if (!prev.initialized || seedOnly)
		return finish([]);

	var newcomer = playingPlayers.find(p => !prevPlayingMpris[p.dbusName]);
	if (newcomer) {
		var newcomerDbus = newcomer.dbusName;
		return finish(pauseMatching(p => p.dbusName !== newcomerDbus));
	}
	if (newExternalIds.length > 0)
		return finish(pauseMatching(null));
	return finish([]);
}

/**
 * @returns {PlaybackOsdState}
 */
function createPlaybackOsdState() {
	return { initialized: false, playingByDbus: {}, pausedAtByDbus: {}, manualAtByDbus: {} };
}

/**
 * @param {PlaybackOsdState | null | undefined} state
 * @param {string | null | undefined} dbusName
 * @param {number} nowMs
 * @returns {PlaybackOsdState}
 */
function noteManualMediaControl(state, dbusName, nowMs) {
	var prev = state || createPlaybackOsdState();
	var dbus = String(dbusName || "").trim();
	if (dbus === "")
		return prev;
	var now = typeof nowMs === "number" && isFinite(nowMs) ? nowMs : 0;
	/** @type {Record<string, number>} */
	var nextManual = Object.assign({}, prev.manualAtByDbus || {});
	nextManual[dbus] = now;
	return {
		initialized: prev.initialized,
		playingByDbus: prev.playingByDbus || {},
		pausedAtByDbus: prev.pausedAtByDbus || {},
		manualAtByDbus: nextManual
	};
}

// Detects MPRIS players that transitioned into playing state (e.g. clicking Play in a browser
// or Spotify) so the track title OSD appears without spamming on startup/reload, lock screen,
// hardware key echoes, ignored utilities, or brief same-track seek/buffer pauses.
/**
 * @param {PlaybackOsdState | null | undefined} state
 * @param {(MprisPlayer | null | undefined)[] | null | undefined} players
 * @param {number} nowMs
 * @param {boolean} [seedOnly]
 * @param {boolean} [locked]
 * @returns {{ player: MprisPlayer | null, nextState: PlaybackOsdState }}
 */
function detectPlaybackOsdStart(state, players, nowMs, seedOnly, locked) {
	var prev = state || createPlaybackOsdState();
	var prevPlaying = prev.playingByDbus || {};
	var prevPaused = prev.pausedAtByDbus || {};
	var prevManual = prev.manualAtByDbus || {};
	var now = typeof nowMs === "number" && isFinite(nowMs) ? nowMs : 0;
	/** @type {Record<string, boolean>} */
	var nextPlaying = {};
	/** @type {Record<string, { atMs: number, title: string }>} */
	var nextPaused = {};
	/** @type {Record<string, number>} */
	var nextManual = {};
	/** @type {MprisPlayer | null} */
	var started = null;

	for (const dbus of Object.keys(prevManual)) {
		var ts = prevManual[dbus];
		if (now >= ts && now - ts < MEDIA_OSD_MANUAL_SUPPRESS_MS)
			nextManual[dbus] = ts;
	}

	for (var i = 0; i < (players || []).length; i++) {
		var p = (players || [])[i];
		if (!p || isIgnoredMprisPlayer(p))
			continue;
		var dbus = String(p.dbusName || "").trim();
		var title = String(p.trackTitle || "").trim();
		if (p.isPlaying) {
			nextPlaying[dbus] = true;
			if (!locked && prev.initialized && !seedOnly && !prevPlaying[dbus] && started === null) {
				var manualSuppressed = nextManual[dbus] !== undefined;
				var paused = prevPaused[dbus];
				var briefSameTrack = !!paused
					&& now >= paused.atMs
					&& (now - paused.atMs) < MEDIA_OSD_BRIEF_PAUSE_MS
					&& (title === "" || title === paused.title);
				if (!manualSuppressed && !briefSameTrack)
					started = p;
			}
		} else if (prevPlaying[dbus]) {
			nextPaused[dbus] = { atMs: now, title: title };
		} else if (prevPaused[dbus] && now >= prevPaused[dbus].atMs && (now - prevPaused[dbus].atMs) < MEDIA_OSD_BRIEF_PAUSE_MS) {
			nextPaused[dbus] = prevPaused[dbus];
		}
	}

	return {
		player: started,
		nextState: {
			initialized: true,
			playingByDbus: nextPlaying,
			pausedAtByDbus: nextPaused,
			manualAtByDbus: nextManual
		}
	};
}

/**
 * @param {PipeWireNode} node
 * @param {Record<string, DeviceMetaEntry | undefined>} metaMap
 * @param {number | null | undefined} currentId
 * @returns {boolean}
 */
function isSourceAvailable(node, metaMap, currentId) {
	var meta = metaMap[node.name];
	return node.id === currentId || !meta || meta.available !== false;
}

// Returns raw Audio/Source node IDs wrapped behind an active echo-cancel virtual Audio/Source.
// Reads only immutable registry fields (never bound node.properties) plus deviceMeta so callers
// stay decoupled from PwObjectTracker.
/**
 * @param {(PipeWireNode | null | undefined)[] | null | undefined} nodes
 * @param {(PipeWireLink | null | undefined)[] | null | undefined} links
 * @param {Record<string, DeviceMetaEntry | undefined> | null | undefined} deviceMeta
 * @param {number | null | undefined} currentId
 * @returns {Record<number, boolean>}
 */
function hiddenEchoCancelSourceIds(nodes, links, deviceMeta, currentId) {
	/** @type {Record<number, boolean>} */
	var hidden = {};
	/** @type {PipeWireNode[]} */
	var liveSources = [];
	/** @type {Record<string, PipeWireNode>} */
	var liveSourceByName = {};
	var hasNamedEchoCancelSource = false;
	var metaMap = deviceMeta || {};

	for (var i = 0; i < (nodes || []).length; i++) {
		var n = (nodes || [])[i];
		if (!n || !n.audio || n.isStream || n.isSink || n.name === "record_mix")
			continue;
		liveSources.push(n);
		var name = String(n.name || "");
		if (name !== "") {
			liveSourceByName[name] = n;
			if (ECHO_CANCEL_NAME_RE.test(name) && isSourceAvailable(n, metaMap, currentId))
				hasNamedEchoCancelSource = true;
		}
	}

	if (liveSources.length < 2)
		return hidden;

	for (var j = 0; j < liveSources.length; j++) {
		var src = liveSources[j];
		var meta = metaMap[src.name];
		var wrapper = meta && typeof meta.wrappedBy === "string" ? meta.wrappedBy : "";
		var wrapperNode = wrapper !== "" && wrapper !== src.name ? liveSourceByName[wrapper] : null;
		if (wrapperNode && isSourceAvailable(wrapperNode, metaMap, currentId))
			hidden[src.id] = true;
	}

	// Direct live-graph fallback before audio-devices.py metadata arrives or if pactl is absent.
	if (hasNamedEchoCancelSource) {
		for (var k = 0; k < (links || []).length; k++) {
			var link = (links || [])[k];
			var raw = link ? link.source : null;
			var cap = link ? link.target : null;
			if (!raw || !cap || !raw.audio || raw.isStream || raw.isSink)
				continue;
			if (!cap.isStream || cap.isSink)
				continue;
			var rawName = String(raw.name || "");
			var capName = String(cap.name || "");
			if (rawName === "record_mix" || ECHO_CANCEL_NAME_RE.test(rawName))
				continue;
			if (ECHO_CANCEL_CAPTURE_RE.test(capName))
				hidden[raw.id] = true;
		}
	}

	return hidden;
}

// Strips PCI/bus addresses, controller boilerplate, and ALSA profile suffixes from PipeWire names.
/**
 * @param {string | null | undefined} raw
 * @returns {string}
 */
function cleanDeviceLabel(raw) {
	var orig = String(raw || "").trim();
	if (orig === "")
		return "";
	var isRawAlsa = DEVICE_ALSA_PREFIX_RE.test(orig);
	var s = orig
		.replace(/^alsa_(?:output|input)\.(?:usb-)?/i, "")
		.replace(DEVICE_PCI_ADDR_RE, " ")
		.replace(DEVICE_PCI_META_RE, "")
		.replace(DEVICE_FAMILY_RE, "");
	if (isRawAlsa)
		s = s.replace(DEVICE_ALSA_SUFFIX_RE, "$1").replace(/-\d{2}$/, "").replace(/_+/g, " ");
	var withoutProfile = s.replace(DEVICE_PROFILE_RE, " ").replace(/\s+/g, " ").trim();
	if (withoutProfile !== "")
		s = withoutProfile;
	var withoutController = s.replace(DEVICE_CONTROLLER_RE, " ").replace(/\s+/g, " ").trim();
	s = withoutController !== "" ? withoutController : s.replace(/\bController\b/ig, " ");
	s = s.replace(/\(\s*\)/g, "").replace(/\s+/g, " ").replace(/^[\s·/.-]+|[\s·/.-]+$/g, "");
	var unwrapped = s.match(/^\(([^()]+)\)$/);
	if (unwrapped)
		s = unwrapped[1].trim();
	return s !== "" ? s : orig;
}

// Filters PipeWire nodes into selectable sinks or sources ({ label, value, icon }).
// Hides unplugged ports unless currently selected, and hides raw sources wrapped behind an active
// echo-cancel virtual source while keeping external inputs visible.
/**
 * @param {(PipeWireNode | null | undefined)[] | null | undefined} nodes
 * @param {(PipeWireLink | null | undefined)[] | null | undefined} links
 * @param {Record<string, DeviceMetaEntry | undefined> | null | undefined} deviceMeta
 * @param {boolean} sinks
 * @param {number | null | undefined} currentId
 * @returns {VisibleDevice[]}
 */
function visibleDevices(nodes, links, deviceMeta, sinks, currentId) {
	var metaMap = deviceMeta || {};
	var hiddenSources = sinks ? {} : hiddenEchoCancelSourceIds(nodes, links, metaMap, currentId);
	return (nodes || []).filter(/** @returns {n is PipeWireNode} */ n => {
		if (!n || !n.audio || n.isStream || n.isSink !== sinks || n.name === "record_mix")
			return false;
		if (!sinks && hiddenSources[n.id])
			return false;
		var meta = metaMap[n.name];
		return n.id === currentId || !meta || meta.available !== false;
	}).map(n => ({
		label: cleanDeviceLabel(n.description || n.nickname || n.name),
		value: n.id,
		icon: metaMap[n.name]?.icon || (sinks ? "speaker" : "mic")
	}));
}
