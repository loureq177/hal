.pragma library

// Pure formatting and parsing helpers for the lock-screen contextual status HUD.
// Keeps battery tone/icon selection, unread badge capping, AI-agent status counts,
// logind sleep-block inhibitor filtering, and multi-layout keyboard short-code
// derivation deterministic and unit-testable outside QML.

var MAX_UNREAD_BADGE = 99;
var MAX_BLOCKER_NAME_CHARS = 20;

/**
 * @typedef {{
 *   name?: string,
 *   layout?: string,
 *   active_layout_index?: number,
 *   active_keymap?: string,
 *   main?: boolean
 * }} HyprKeyboard
 */

/** @type {Record<string, boolean>} */
var ENGLISH_LAYOUT_CODES = {
	us: true,
	gb: true,
	uk: true,
	au: true,
	nz: true,
	ie: true,
	za: true
};

/** @type {Record<string, string>} */
var LAYOUT_CODE_OVERRIDES = {
	ara: "AR",
	latam: "ES",
	epo: "EO",
	il: "HE",
	ir: "FA"
};

var KEYMAP_PREFIX_CODES = [
	["english", "EN"],
	["polish", "PL"],
	["german", "DE"],
	["french", "FR"],
	["spanish", "ES"],
	["italian", "IT"],
	["portuguese", "PT"],
	["ukrainian", "UA"],
	["russian", "RU"],
	["czech", "CZ"],
	["slovak", "SK"],
	["dutch", "NL"],
	["swedish", "SE"],
	["norwegian", "NO"],
	["finnish", "FI"],
	["danish", "DK"],
	["japanese", "JP"],
	["korean", "KR"],
	["arabic", "AR"],
	["hebrew", "HE"],
	["turkish", "TR"],
	["greek", "GR"]
];

/**
 * @param {boolean} present
 * @param {number} percent
 * @param {boolean} plugged
 * @param {boolean} charging
 * @param {boolean} careHeld
 * @returns {{ label: string, icon: string, tone: string, percent: number } | null}
 */
function formatBattery(present, percent, plugged, charging, careHeld) {
	if (!present)
		return null;
	var raw = Number(percent);
	var pct = isFinite(raw) ? Math.max(0, Math.min(100, Math.round(raw))) : 0;
	var isPlugged = !!plugged;
	var isCharging = !!charging;
	var isCareHeld = isPlugged && !isCharging && !!careHeld;

	var tone = "normal";
	if (!isPlugged && pct <= 10)
		tone = "critical";
	else if (!isPlugged && pct <= 30)
		tone = "warning";
	else if (isCharging)
		tone = "charging";

	var icon = isCharging ? "zap"
		: isCareHeld ? "shield"
		: isPlugged ? "plug"
		: "battery-medium";

	return {
		label: pct + "%",
		icon: icon,
		tone: tone,
		percent: pct
	};
}

/**
 * @param {number | null | undefined} count
 * @returns {number}
 */
function clampCount(count) {
	var raw = Number(count);
	return isFinite(raw) && raw > 0 ? Math.floor(raw) : 0;
}

/**
 * @param {number | null | undefined} count
 * @returns {string}
 */
function formatUnreadCount(count) {
	var n = clampCount(count);
	if (n <= 0)
		return "";
	return n > MAX_UNREAD_BADGE ? (MAX_UNREAD_BADGE + "+") : String(n);
}

// Formats privacy-safe AI-agent counts for the lock-screen HUD (never names, titles,
// or summaries). Returns null when no agents are active or waiting.
/**
 * @param {number | null | undefined} working
 * @param {number | null | undefined} needsYou
 * @param {number | null | undefined} [done]
 * @returns {{ label: string, tone: string, pulsing: boolean } | null}
 */
function formatAgentsBadge(working, needsYou, done) {
	var w = clampCount(working);
	var ny = clampCount(needsYou);
	var d = clampCount(done);
	if (w === 0 && ny === 0 && d === 0)
		return null;

	var label = ny > 0 && w > 0
		? ny + " needs you · " + w + " working"
		: ny > 0
			? ny + (ny === 1 ? " agent needs you" : " agents need you")
			: w > 0
				? w + (w === 1 ? " agent working" : " agents working")
				: d + (d === 1 ? " agent done" : " agents done");

	return {
		label: label,
		tone: ny > 0 ? "warning" : w > 0 ? "working" : "done",
		pulsing: w > 0
	};
}

// Unifies AI-agent counts and active sleep-blocking work into one clean activity chip.
// Active agents (needs-you or working) take precedence over generic sleep blockers so the
// lock screen never shows duplicate working pills side by side; active sleep blockers take
// precedence over passive "done" agent counts.
/**
 * @param {string | null | undefined} workingLabel
 * @param {number | null | undefined} agentsWorking
 * @param {number | null | undefined} agentsNeedsYou
 * @param {number | null | undefined} [agentsDone]
 * @param {boolean} [hasPendingPower]
 * @returns {{ label: string, tone: string, pulsing: boolean } | null}
 */
function formatActivity(workingLabel, agentsWorking, agentsNeedsYou, agentsDone, hasPendingPower) {
	var agents = formatAgentsBadge(agentsWorking, agentsNeedsYou, agentsDone);
	var work = !hasPendingPower && typeof workingLabel === "string" ? workingLabel.trim() : "";
	if (agents && (agents.tone === "warning" || agents.tone === "working"))
		return agents;
	if (work !== "")
		return { label: work, tone: "working", pulsing: true };
	return agents;
}

/**
 * @param {unknown} raw
 * @returns {Record<string, any> | null}
 */
function parseJsonSafe(raw) {
	if (typeof raw !== "string")
		return raw && typeof raw === "object" ? raw : null;
	var text = raw.trim();
	if (text === "")
		return null;
	try {
		return JSON.parse(text);
	} catch (e) {
		return null;
	}
}

/**
 * @param {string} name
 * @returns {string}
 */
function truncateBlockerName(name) {
	if (name.length <= MAX_BLOCKER_NAME_CHARS)
		return name;
	return name.slice(0, MAX_BLOCKER_NAME_CHARS - 1).trim() + "…";
}

// Formats active logind sleep-block inhibitors (from PowerModel.parseSleepBlockers)
// into a concise lock-HUD working label with case-insensitive deduplication.
/**
 * @param {ReadonlyArray<{ who?: string }> | null | undefined} blockers
 * @returns {string}
 */
function formatWorkingLabel(blockers) {
	if (!Array.isArray(blockers) || blockers.length === 0)
		return "";
	/** @type {Record<string, boolean>} */
	var seen = {};
	/** @type {string[]} */
	var names = [];
	for (var i = 0; i < blockers.length; i++) {
		var who = String((blockers[i] && blockers[i].who) || "").trim() || "Task";
		var key = who.toLowerCase();
		if (seen[key])
			continue;
		seen[key] = true;
		names.push(who);
	}
	var primary = truncateBlockerName(names[0]);
	return names.length > 1 ? (primary + " +" + (names.length - 1) + " working") : (primary + " working");
}

/**
 * @param {string | null | undefined} code
 * @returns {string}
 */
function normalizeLayoutBase(code) {
	var clean = String(code || "").trim().toLowerCase();
	clean = clean.replace(/[(:].*$/, "").trim();
	return clean;
}

/**
 * @param {string | null | undefined} keymap
 * @returns {string}
 */
function codeFromKeymap(keymap) {
	var lower = String(keymap || "").trim().toLowerCase();
	if (lower === "")
		return "";
	for (var i = 0; i < KEYMAP_PREFIX_CODES.length; i++) {
		if (lower.indexOf(KEYMAP_PREFIX_CODES[i][0]) === 0)
			return KEYMAP_PREFIX_CODES[i][1];
	}
	var letters = lower.replace(/[^a-z]/g, "");
	return letters.length >= 2 ? letters.slice(0, 2).toUpperCase() : letters.toUpperCase();
}

/**
 * @param {string | null | undefined} layoutId
 * @param {string | null | undefined} keymap
 * @param {ReadonlyArray<string> | null | undefined} [allLayouts]
 * @returns {string}
 */
function layoutShortCode(layoutId, keymap, allLayouts) {
	var base = normalizeLayoutBase(layoutId);
	if (base !== "") {
		if (ENGLISH_LAYOUT_CODES[base]) {
			var englishCount = 0;
			var list = Array.isArray(allLayouts) ? allLayouts : [];
			for (var i = 0; i < list.length; i++) {
				if (ENGLISH_LAYOUT_CODES[normalizeLayoutBase(list[i])])
					englishCount += 1;
			}
			return englishCount > 1 ? base.toUpperCase() : "EN";
		}
		if (LAYOUT_CODE_OVERRIDES[base])
			return LAYOUT_CODE_OVERRIDES[base];
		if (/^[a-z]{2,3}$/.test(base))
			return base.toUpperCase();
	}
	return codeFromKeymap(keymap);
}

/**
 * @param {HyprKeyboard | null | undefined} keyboard
 * @returns {string[]}
 */
function extractLayouts(keyboard) {
	if (!keyboard || typeof keyboard !== "object")
		return [];
	var raw = String(keyboard.layout || "").split(",");
	var out = [];
	for (var i = 0; i < raw.length; i++) {
		var part = raw[i].trim();
		if (part !== "")
			out.push(part);
	}
	return out;
}

// Parses `hyprctl devices -j` output and returns the active short layout code ONLY
// when the active keyboard has more than one layout configured.
/**
 * @param {unknown} rawJson
 * @returns {{ code: string, keymap: string, count: number } | null}
 */
function parseKeyboardLayout(rawJson) {
	var parsed = parseJsonSafe(rawJson);
	/** @type {HyprKeyboard[]} */
	var keyboards = parsed && Array.isArray(parsed.keyboards) ? parsed.keyboards : [];
	if (keyboards.length === 0)
		return null;

	/** @type {HyprKeyboard | null} */
	var chosen = null;
	for (var i = 0; i < keyboards.length; i++) {
		if (keyboards[i] && keyboards[i].main === true) {
			chosen = keyboards[i];
			break;
		}
	}
	if (!chosen) {
		for (var j = 0; j < keyboards.length; j++) {
			if (extractLayouts(keyboards[j]).length > 1) {
				chosen = keyboards[j];
				break;
			}
		}
	}
	if (!chosen)
		chosen = keyboards[0];

	var layouts = extractLayouts(chosen);
	if (layouts.length <= 1)
		return null;

	var idx = typeof chosen.active_layout_index === "number"
		&& chosen.active_layout_index >= 0
		&& chosen.active_layout_index < layouts.length
		? chosen.active_layout_index
		: 0;
	var code = layoutShortCode(layouts[idx], chosen.active_keymap, layouts);
	if (code === "")
		return null;

	return {
		code: code,
		keymap: String(chosen.active_keymap || ""),
		count: layouts.length
	};
}
