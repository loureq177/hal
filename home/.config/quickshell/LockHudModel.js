.pragma library

// Pure formatting and parsing helpers for the lock-screen contextual status HUD.
// Keeps battery tone/icon selection, unread badge capping, logind sleep-block
// inhibitor filtering, and multi-layout keyboard short-code derivation deterministic
// and unit-testable outside QML.

var MAX_UNREAD_BADGE = 99;
var MAX_BLOCKER_NAME_CHARS = 20;

var ENGLISH_LAYOUT_CODES = {
	us: true,
	gb: true,
	uk: true,
	au: true,
	nz: true,
	ie: true,
	za: true
};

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

function formatUnreadCount(count) {
	var raw = Number(count);
	var n = isFinite(raw) ? Math.floor(raw) : 0;
	if (n <= 0)
		return "";
	return n > MAX_UNREAD_BADGE ? (MAX_UNREAD_BADGE + "+") : String(n);
}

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

function truncateBlockerName(name) {
	if (name.length <= MAX_BLOCKER_NAME_CHARS)
		return name;
	return name.slice(0, MAX_BLOCKER_NAME_CHARS - 1).trim() + "…";
}

// Parses `busctl call org.freedesktop.login1 /org/freedesktop/login1
// org.freedesktop.login1.Manager ListInhibitors --json=short` output and returns
// the active sleep-block summary, ignoring delay locks and non-sleep (e.g. awake idle) locks.
function parseSleepBlockInhibitors(rawJson) {
	var parsed = parseJsonSafe(rawJson);
	if (!parsed)
		return null;
	var rows = Array.isArray(parsed) ? parsed
		: (parsed.data && Array.isArray(parsed.data[0]) ? parsed.data[0] : []);
	var seen = {};
	var names = [];
	for (var i = 0; i < rows.length; i++) {
		var row = rows[i];
		if (!Array.isArray(row) || row.length < 4)
			continue;
		var whatTokens = String(row[0] || "").split(":");
		var mode = String(row[3] || "").trim();
		if (mode !== "block" || whatTokens.indexOf("sleep") < 0)
			continue;
		var who = String(row[1] || "").trim() || "Task";
		var key = who.toLowerCase();
		if (seen[key])
			continue;
		seen[key] = true;
		names.push(who);
	}
	if (names.length === 0)
		return null;
	var primary = truncateBlockerName(names[0]);
	var label = names.length > 1
		? (primary + " +" + (names.length - 1) + " working")
		: (primary + " working");
	return {
		label: label,
		who: primary,
		count: names.length
	};
}

function normalizeLayoutBase(code) {
	var clean = String(code || "").trim().toLowerCase();
	clean = clean.replace(/[(:].*$/, "").trim();
	return clean;
}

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
function parseKeyboardLayout(rawJson) {
	var parsed = parseJsonSafe(rawJson);
	var keyboards = parsed && Array.isArray(parsed.keyboards) ? parsed.keyboards : [];
	if (keyboards.length === 0)
		return null;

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
