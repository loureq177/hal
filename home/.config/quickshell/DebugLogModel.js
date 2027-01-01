.pragma library

// Bounded JSONL parser and formatting helpers for ~/.local/state/shell-debug/errors.jsonl.

var MAX_TAIL_BYTES = 65536;
var MAX_TAIL_LINES = 60;
var MAX_DISPLAY_ENTRIES = 25;

var SHORT_MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

/**
 * @typedef {{
 *   key: string,
 *   ts: string,
 *   timeLabel: string,
 *   source: string,
 *   severity: "error" | "warn",
 *   location: string,
 *   message: string,
 *   count: number
 * }} DebugEntry
 */

/**
 * @param {number} n
 * @returns {string}
 */
function _pad2(n) {
	return (n < 10 ? "0" : "") + n;
}

/**
 * @param {string | null | undefined} ts
 * @param {number} [nowMs]
 * @returns {string}
 */
function formatTimestamp(ts, nowMs) {
	var raw = String(ts || "").trim();
	if (raw === "")
		return "";
	var ms = Date.parse(raw);
	if (!isFinite(ms))
		return "";
	var d = new Date(ms);
	var now = new Date(isFinite(/** @type {number} */ (nowMs)) ? /** @type {number} */ (nowMs) : Date.now());
	var hhmm = _pad2(d.getHours()) + ":" + _pad2(d.getMinutes());
	var sameDay = d.getFullYear() === now.getFullYear()
		&& d.getMonth() === now.getMonth()
		&& d.getDate() === now.getDate();
	if (sameDay)
		return hhmm + ":" + _pad2(d.getSeconds());
	return SHORT_MONTHS[d.getMonth()] + " " + d.getDate() + " " + hhmm;
}

/**
 * @param {unknown} rawMsg
 * @param {unknown} [rawFallback]
 * @returns {string}
 */
function _cleanMessage(rawMsg, rawFallback) {
	var s = String(rawMsg || "").trim();
	if (s === "")
		s = String(rawFallback || "").trim();
	return s.replace(/\r?\n+/g, " · ").replace(/\s{2,}/g, " ").trim();
}

/**
 * @param {string | null | undefined} text
 * @param {number} [maxEntries]
 * @param {number} [nowMs]
 * @returns {DebugEntry[]}
 */
function parseTail(text, maxEntries, nowMs) {
	var limit = (typeof maxEntries === "number" && maxEntries > 0) ? Math.floor(maxEntries) : MAX_DISPLAY_ENTRIES;
	var raw = String(text || "");
	if (raw === "")
		return [];

	var lines = raw.split(/\r?\n/);
	/** @type {Record<string, DebugEntry>} */
	var byKey = {};
	/** @type {DebugEntry[]} */
	var order = [];

	// Walk newest-to-oldest so each deduplicated entry keeps its latest timestamp and order.
	for (var i = lines.length - 1; i >= 0; i--) {
		var line = lines[i].trim();
		if (line === "")
			continue;
		var parsed = null;
		try {
			parsed = JSON.parse(line);
		} catch (e) {
			continue;
		}
		if (!parsed || typeof parsed !== "object" || Array.isArray(parsed))
			continue;

		var source = String(parsed.source || "").trim() || "system";
		var sevRaw = String(parsed.severity || "").trim().toLowerCase();
		/** @type {"error" | "warn"} */
		var severity = (sevRaw === "error" || sevRaw === "critical") ? "error" : "warn";
		var location = String(parsed.location || "").trim();
		var message = _cleanMessage(parsed.message, parsed.raw);
		if (message === "" && location === "")
			continue;
		if (message === "")
			message = location;

		var ts = String(parsed.ts || "").trim();
		var fp = String(parsed.fingerprint || "").trim();
		var key = fp !== "" ? fp : (source + "|" + severity + "|" + location + "|" + message);

		if (Object.prototype.hasOwnProperty.call(byKey, key)) {
			byKey[key].count += 1;
			continue;
		}
		if (order.length >= limit)
			continue;

		var entry = {
			key: key,
			ts: ts,
			timeLabel: formatTimestamp(ts, nowMs),
			source: source,
			severity: severity,
			location: location,
			message: message,
			count: 1
		};
		byKey[key] = entry;
		order.push(entry);
	}
	return order;
}

/**
 * @param {ReadonlyArray<{ severity?: string, count?: number }> | null | undefined} entries
 * @returns {{ errors: number, warnings: number, total: number }}
 */
function summarizeEntries(entries) {
	var errors = 0;
	var warnings = 0;
	if (!Array.isArray(entries))
		return { errors: 0, warnings: 0, total: 0 };
	for (var i = 0; i < entries.length; i++) {
		var e = entries[i];
		if (!e)
			continue;
		var n = Math.max(1, Number(e.count) || 1);
		if (e.severity === "error")
			errors += n;
		else
			warnings += n;
	}
	return { errors: errors, warnings: warnings, total: errors + warnings };
}

/**
 * @param {boolean} watching
 * @param {number} errors
 * @param {number} warnings
 * @returns {string}
 */
function formatSummary(watching, errors, warnings) {
	var errCount = Math.max(0, Number(errors) || 0);
	var warnCount = Math.max(0, Number(warnings) || 0);
	var parts = [];
	if (errCount > 0)
		parts.push(errCount + (errCount === 1 ? " error" : " errors"));
	if (warnCount > 0)
		parts.push(warnCount + (warnCount === 1 ? " warning" : " warnings"));
	if (parts.length === 0)
		return watching ? "Watching · no errors" : "Off";
	return (watching ? "Watching" : "Off") + " · " + parts.join(", ");
}
