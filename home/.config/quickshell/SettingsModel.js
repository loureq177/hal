.pragma library

// Pure domain model for Settings, Hyprland Lua/idle/XKB codecs, and display arrangement geometry.

// --- Lua & config codecs -----------------------------------------------------

function quote(text) {
	return '"' + String(text).replace(/\\/g, "\\\\").replace(/"/g, '\\"').replace(/\n/g, "\\n") + '"';
}

function unquote(lit) {
	return lit.slice(1, -1).replace(/\\(["\\nt])/g, (_, c) => c === "n" ? "\n" : c === "t" ? "\t" : c);
}

function literal(v) {
	return typeof v === "boolean" || typeof v === "number" ? String(v) : quote(v);
}

// Formats a `return { ... }` Lua table. With `raw`, values are already Lua expressions;
// otherwise values are plain objects formatted as `{ k = v, ... }` (skipping undefined/null).
function formatTable(header, map, raw) {
	var formatKey = f => /^[A-Za-z_]\w*$/.test(f) ? f : "[" + quote(f) + "]";
	var lines = Object.keys(map).sort().map(k => {
		var v = map[k];
		var body = raw ? String(v) : "{ " + Object.keys(v).filter(f => v[f] !== undefined && v[f] !== null)
			.map(f => formatKey(f) + " = " + literal(v[f])).join(", ") + " }";
		return "\t[" + quote(k) + "] = " + body + ",";
	});
	return header + "return {\n" + lines.join("\n") + (lines.length > 0 ? "\n" : "") + "}\n";
}

// Parses a `return { ["k"] = ... }` Lua table. With `raw`, keeps values as raw Lua strings;
// otherwise parses `{ field = "str"|num|bool, ... }` (including `["quoted"] = ...`) into JS objects.
function parseTable(text, raw) {
	var found = {};
	for (const line of String(text || "").split("\n")) {
		var m = /^\s*\[("(?:[^"\\]|\\.)*")\]\s*=\s*(.+?)\s*,?\s*$/.exec(line);
		if (!m)
			continue;
		var key = unquote(m[1]);
		if (raw) {
			found[key] = m[2];
			continue;
		}
		var body = /^\{(.*)\}$/.exec(m[2]);
		if (!body)
			continue;
		var entry = {};
		var re = /(?:\[("(?:[^"\\]|\\.)*")\]|(\w+))\s*=\s*("(?:[^"\\]|\\.)*"|true|false|-?\d+(?:\.\d+)?)/g, f;
		while ((f = re.exec(body[1])) !== null) {
			var k = f[1] ? unquote(f[1]) : f[2];
			var v = f[3];
			entry[k] = v.startsWith('"') ? unquote(v) : v === "true" ? true : v === "false" ? false : Number(v);
		}
		found[key] = entry;
	}
	return found;
}

function luaTree(name, value) {
	return name.split(/[:.]/).reverse().reduce((inner, part) => "{ [" + quote(part) + "] = " + inner + " }", value);
}

function monitorCall(m, savedDisplays, change) {
	var out = displayOutput(m);
	if (change && change.disabled === true)
		return "hl.monitor({ output = " + quote(out) + ", disabled = true })";
	var saved = savedDisplays && savedDisplays[out];
	var f = Object.assign({ mode: currentMode(m), position: m.x + "x" + m.y, scale: m.scale, transform: m.transform },
		saved && saved.vrr !== undefined ? { vrr: saved.vrr } : {}, change);
	return "hl.monitor({ output = " + quote(out) + ", mode = " + quote(f.mode) + ", position = " + quote(f.position)
		+ ", scale = " + f.scale + ", transform = " + f.transform
		+ (f.vrr !== undefined ? ", vrr = " + f.vrr : "")
		+ (change && change.disabled === false ? ", disabled = false" : "") + " })";
}

function parseIdle(text) {
	var found = {};
	for (const line of String(text || "").split("\n")) {
		var m = /^\$(\w+)\s*=\s*(\d+)\s*$/.exec(line);
		if (m)
			found[m[1]] = Number(m[2]);
	}
	return found;
}

function formatIdle(map) {
	return "# Written by the shell's settings: hypridle's times in seconds, over\n"
		+ "# hypridle.conf's. A line taken out goes back to it.\n"
		+ Object.keys(map).sort().map(k => "$" + k + " = " + map[k] + "\n").join("");
}

function parseXkbLayouts(text) {
	var raw = String(text || "");
	var start = raw.indexOf("! layout");
	if (start < 0)
		return [];
	var end = raw.indexOf("!", start + 1);
	var block = end < 0 ? raw.slice(start) : raw.slice(start, end);
	return block.split("\n").slice(1).map(l => /^\s+(\S+)\s+(.+)$/.exec(l)).filter(m => m)
		.map(m => ({ label: m[2].trim(), value: m[1] })).sort((a, b) => a.label.localeCompare(b.label));
}

// --- Display helpers ---------------------------------------------------------

function isActiveMonitor(m) {
	return !m.disabled && m.x > -10000;
}

function displayOutput(m) {
	return m.description ? "desc:" + m.description : m.name;
}

function layoutKey(outputs) {
	return "layout:" + outputs.slice().sort().join("|");
}

function isLayoutKey(key) {
	return String(key || "").startsWith("layout:");
}

// Clean wp_fractional_scale_v1 (N/120) scale factors across 50%..300%: 5% steps through 200%,
// 10%/25% steps above 200%, plus standard thirds/sixths (67%, 83%, 133%, 167%, 233%, 267%).
// Every value is an exact N/120 multiple so clients and Hyprland stay on the same fractional grid
// (paired with debug.disable_scale_checks in hyprland.lua so Hyprland accepts non-divisor steps).
var SCALES = (function() {
	var ks = [80, 100, 160, 200, 270, 280, 320, 330];
	for (var k = 60; k <= 240; k += 6)
		ks.push(k);
	for (var k2 = 252; k2 <= 360; k2 += 12)
		ks.push(k2);
	return ks.sort((a, b) => a - b).map(n => n / 120);
})();

function scales() {
	return SCALES.slice();
}

function savedDisplayOutputs(savedDisplays) {
	var outputSet = {};
	for (const k of Object.keys(savedDisplays || {})) {
		if (isLayoutKey(k)) {
			for (const o of Object.keys(savedDisplays[k] ?? {}))
				outputSet[o] = true;
		} else {
			outputSet[k] = true;
		}
	}
	return Object.keys(outputSet);
}

function deleteDisplayFields(savedDisplays, outputs, fields, dropKeys) {
	var kept = Object.assign({}, savedDisplays);
	for (const k of (dropKeys || []))
		delete kept[k];
	for (const o of outputs) {
		if (!kept[o])
			continue;
		var d = Object.assign({}, kept[o]);
		for (const f of fields)
			delete d[f];
		if (Object.keys(d).length === 0)
			delete kept[o];
		else
			kept[o] = d;
	}
	return kept;
}

// Match Hyprland's wp_fractional_scale_v1 (N/120) rounding for 2-decimal IPC scales like 1.33.
function snapScale(scale) {
	var s = Number(scale);
	if (!Number.isFinite(s) || s <= 0)
		return 1;
	var n = Math.round(s * 120) / 120;
	return n > 0 && Math.abs(n - s) < 0.005 ? n : s;
}

function logicalSize(m, change) {
	var mode = change?.mode;
	var mw = m.width, mh = m.height;
	var parsed = typeof mode === "string" ? /^(\d+)x(\d+)/.exec(mode) : null;
	if (parsed) {
		mw = Number(parsed[1]);
		mh = Number(parsed[2]);
	}
	var scale = snapScale(change?.scale !== undefined ? change.scale : m.scale);
	var transform = change?.transform !== undefined ? change.transform : (m.transform ?? 0);
	var w = Math.round(mw / scale), h = Math.round(mh / scale);
	return transform % 2 === 1 ? { w: h, h: w } : { w: w, h: h };
}

function currentMode(m) {
	return m.width + "x" + m.height + "@" + m.refreshRate.toFixed(2);
}

function builtIn(m) {
	return /^(eDP|LVDS|DSI)/.test(m.name);
}

function displayName(m) {
	if (builtIn(m))
		return "Built-in display";
	var named = [m.make, m.model].filter(t => t && t !== "Unknown").join(" ").trim();
	return named || m.description || m.name;
}

function monitorTabs(monitors) {
	var list = Array.isArray(monitors) ? monitors : [];
	var counts = {};
	for (const m of list) {
		var base = displayName(m);
		counts[base] = (counts[base] || 0) + 1;
	}
	return list.map(m => {
		var base = displayName(m);
		var label = counts[base] > 1 ? base + " (" + m.name + ")" : base;
		if (m.disabled)
			label += " (Off)";
		return { key: m.name, label: label, icon: m.disabled ? "eye-off" : "monitor" };
	});
}

// --- Entry formatting, parsing, stepping & colors ----------------------------

function hyprColorInput(reported) {
	var m = /^([0-9a-f]{2})([0-9a-f]{6})\b/i.exec(String(reported).trim());
	return m ? "rgba(" + m[2] + m[1] + ")" : String(reported);
}

function isFractionPercent(e) {
	return !!(e && e.unit === "%" && (e.kind === "int" || e.kind === "float") && e.max !== null && e.max !== undefined && e.max <= 1);
}

function display(e) {
	if (e.valueText !== undefined)
		return e.valueText;
	if (e.kind === "bool")
		return e.value ? "On" : "Off";
	if (e.kind === "enum")
		return String((e.choices ?? []).find(c => c.value === e.value)?.label ?? e.value);
	if (e.unit === "%" && (e.kind === "int" || e.kind === "float"))
		return Math.round(Number(e.value) * (isFractionPercent(e) ? 100 : 1)) + "%";
	if (e.unit && (e.kind === "int" || e.kind === "float"))
		return Number(Number(e.value).toFixed(3)) + (/^[a-z]/.test(e.unit) ? " " : "") + e.unit;
	if (e.kind === "float")
		return String(Number(Number(e.value).toFixed(3)));
	if (e.kind === "color" && e.source === "hyprland")
		return hyprColorInput(e.value);
	return ["", "[[EMPTY]]"].includes(String(e.value)) ? (e.emptyLabel ?? "None") : String(e.value);
}

function inputText(e) {
	if (e.kind === "enum" && hasSlider(e))
		return display(e);
	if (e.kind === "color" && e.source === "hyprland")
		return hyprColorInput(e.value);
	if (isFractionPercent(e))
		return Math.round(Number(e.value) * 100) + "%";
	if (e.kind === "float")
		return String(Number(Number(e.value).toFixed(4)));
	return String(e.value);
}

function range(e) {
	if (!e)
		return "";
	if (e.kind === "enum" && hasSlider(e))
		return " (" + e.choices[0].label + "–" + e.choices[e.choices.length - 1].label + ")";
	if (e.min === null || e.min === undefined || e.max === null || e.max === undefined)
		return "";
	if (isFractionPercent(e))
		return " (" + Math.round(e.min * 100) + "–" + Math.round(e.max * 100) + "%)";
	return " (" + e.min + "–" + e.max + ")";
}

function describe(e) {
	var more = e.section !== "advanced" ? ""
		: e.source === "hyprland" ? e.name + range(e) + " · default " + display(Object.assign({}, e, { value: e.defaultValue }))
		: e.source === "ui" ? e.name + " in ui.toml" : "";
	return [e.desc || "", more].filter(t => t !== "").join(" · ");
}

function swatch(e) {
	if (e.presets)
		return String(e.value);
	if (e.kind !== "color")
		return "";
	var v = String(e.value).trim();
	var m = /^([0-9a-f]{2})([0-9a-f]{6})\b/i.exec(v);
	if (e.source === "hyprland" && m)
		return "#" + m[1] + m[2];
	var rgba = /^rgba\(([0-9a-f]{6})([0-9a-f]{2})\)$/i.exec(v);
	return rgba ? "#" + rgba[2] + rgba[1] : /^#[0-9a-f]{6}$/i.test(v) ? v : "";
}

function parse(e, text) {
	var t = String(text).trim();
	if (e.kind === "enum" && hasSlider(e)) {
		if (typeof e.custom === "function")
			return e.custom(t);
		var exact = (e.choices ?? []).find(c => String(c.label).toLowerCase() === t.toLowerCase());
		if (exact)
			return exact.value;
		var numMatch = /^(-?\d+(?:[.,]\d+)?)/.exec(t);
		if (!numMatch)
			return undefined;
		var numVal = Number(numMatch[1].replace(",", "."));
		var nums = (e.choices ?? []).filter(c => typeof c.value === "number");
		if (nums.length === 0 || isNaN(numVal) || numVal < nums[0].value || numVal > nums[nums.length - 1].value)
			return undefined;
		return nums.reduce((best, c) => Math.abs(c.value - numVal) < Math.abs(best.value - numVal) ? c : best, nums[0]).value;
	}
	if (e.kind !== "int" && e.kind !== "float")
		return t;
	var hasPercent = e.unit === "%" && t.endsWith("%");
	if (e.unit) {
		if (t.endsWith(e.unit))
			t = t.slice(0, -e.unit.length).trim();
		else if (e.unit === "×" && /[xX]$/.test(t))
			t = t.slice(0, -1).trim();
	}
	var n = Number(t.replace(",", "."));
	if (t === "" || isNaN(n))
		return undefined;
	if (isFractionPercent(e) && (hasPercent || (n > e.max && n <= 100 && /^\d+$/.test(t))))
		n = n / 100;
	var out = e.kind === "int" ? Math.round(n) : Number(n.toFixed(4));
	if ((e.min !== null && e.min !== undefined && out < e.min) || (e.max !== null && e.max !== undefined && out > e.max))
		return undefined;
	return out;
}

function clamp(e, n) {
	if (e.min !== null && e.min !== undefined)
		n = Math.max(e.min, n);
	if (e.max !== null && e.max !== undefined)
		n = Math.min(e.max, n);
	return e.kind === "float" ? Number(n.toFixed(4)) : n;
}

function stepped(e, delta) {
	if (e.kind === "bool")
		return delta > 0;
	if (e.kind === "enum") {
		if (!e.choices || e.choices.length === 0)
			return undefined;
		var i = e.choices.findIndex(c => c.value === e.value);
		return e.choices[Math.max(0, Math.min(e.choices.length - 1, i + delta))].value;
	}
	if (e.kind === "int" || e.kind === "float")
		return clamp(e, Number(e.value) + delta * e.step);
	return undefined;
}

function canStep(e) {
	if (e && e.stepCustom && !e.readOnly)
		return true;
	if (!e || e.stepless || e.readOnly)
		return false;
	if (e.kind === "enum")
		return Array.isArray(e.choices) && e.choices.length > 1;
	return stepped(e, 1) !== undefined || stepped(e, -1) !== undefined;
}

function hasSlider(e) {
	if (!e || e.readOnly)
		return false;
	if (e.slider && Array.isArray(e.choices) && e.choices.length > 1)
		return true;
	return (e.kind === "int" || e.kind === "float")
		&& e.min !== null && e.min !== undefined
		&& e.max !== null && e.max !== undefined
		&& e.max > e.min;
}

// --- 2D monitor arrangement geometry -----------------------------------------

function overlaps(a, b) {
	return a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
}

function touching(a, b) {
	var side = (a.x + a.w === b.x || b.x + b.w === a.x) && a.y < b.y + b.h && b.y < a.y + a.h;
	var stacked = (a.y + a.h === b.y || b.y + b.h === a.y) && a.x < b.x + b.w && b.x < a.x + a.w;
	return side || stacked;
}

function apart(draft) {
	if (draft.length < 2)
		return false;
	var seen = { 0: true };
	var queue = [0];
	var count = 1;
	while (queue.length > 0) {
		var cur = queue.shift();
		for (var j = 0; j < draft.length; j++) {
			if (!seen[j] && touching(draft[cur], draft[j])) {
				seen[j] = true;
				count++;
				queue.push(j);
			}
		}
	}
	return count < draft.length;
}

function layoutValid(draft) {
	for (var i = 0; i < draft.length; i++)
		for (var j = i + 1; j < draft.length; j++)
			if (overlaps(draft[i], draft[j]))
				return false;
	return !apart(draft);
}

function canTouch(draft, i, x, y) {
	var moved = Object.assign({}, draft[i], { x: x, y: y });
	return !draft.some((o, j) => j !== i && overlaps(moved, o))
		&& draft.some((o, j) => j !== i && touching(moved, o));
}

function canPlace(draft, i, x, y) {
	var moved = Object.assign({}, draft[i], { x: x, y: y });
	if (draft.some((o, j) => j !== i && overlaps(moved, o)))
		return false;
	var next = draft.slice();
	next[i] = moved;
	return !apart(next);
}

function edgeStops(oStart, oLen, sLen) {
	return [oStart - sLen, oStart, oStart + oLen - sLen, oStart + oLen];
}

function alignAnchors(oStart, oLen, sLen) {
	return [oStart, oStart + oLen - sLen, Math.round(oStart + (oLen - sLen) / 2)];
}

function snapInto(placed, item) {
	var trial = placed.concat([item]);
	if (!canPlace(trial, placed.length, item.x, item.y)) {
		var p = snapped(trial, placed.length, item.x, item.y, 14);
		item.x = p.x;
		item.y = p.y;
	}
	placed.push(item);
}

function shiftAxis(peerOrig, ancOrig, ancOld, ancPos, ancNew) {
	return peerOrig >= ancOrig + ancOld - 1
		? peerOrig + (ancPos + ancNew) - (ancOrig + ancOld)
		: ancPos + (peerOrig - ancOrig);
}

function moveStop(draft, selected, dx, dy) {
	var s = draft[selected];
	if (!s || draft.length < 2)
		return null;
	var horizontal = dx !== 0;
	var dir = horizontal ? dx : dy;
	var at = horizontal ? s.x : s.y;
	var size = horizontal ? s.w : s.h;
	var stops = [];
	for (const o of draft) {
		if (o === s)
			continue;
		stops = stops.concat(edgeStops(horizontal ? o.x : o.y, horizontal ? o.w : o.h, size));
	}
	stops = stops.filter(v => dir > 0 ? v > at : v < at).sort((a, b) => dir > 0 ? a - b : b - a);
	for (const v of stops) {
		var nx = horizontal ? v : s.x, ny = horizontal ? s.y : v;
		if (canPlace(draft, selected, nx, ny))
			return { x: nx, y: ny };
	}
	// Cross-axis fallback: slide flush onto the nearest neighbor edge in `dir` without leaving a gap.
	var best = null, bestPrimary = Infinity, bestSecondary = Infinity;
	for (const o of draft) {
		if (o === s)
			continue;
		var target = horizontal ? (dir > 0 ? o.x + o.w : o.x - s.w) : (dir > 0 ? o.y + o.h : o.y - s.h);
		if (dir > 0 ? target <= at : target >= at)
			continue;
		var pDist = Math.abs(target - at);
		var oStart = horizontal ? o.y : o.x, oLen = horizontal ? o.h : o.w;
		var sStart = horizontal ? s.y : s.x, sLen = horizontal ? s.h : s.w;
		for (const sec of alignAnchors(oStart, oLen, sLen)) {
			var cx = horizontal ? target : sec;
			var cy = horizontal ? sec : target;
			if (!canPlace(draft, selected, cx, cy))
				continue;
			var sDist = Math.abs(sec - sStart);
			if (pDist < bestPrimary || (pDist === bestPrimary && sDist < bestSecondary)) {
				best = { x: cx, y: cy };
				bestPrimary = pDist;
				bestSecondary = sDist;
			}
		}
	}
	return best;
}

function snapped(draft, i, x, y, reach) {
	var s = draft[i], bestX = null, bestY = null;
	if (!s || draft.length < 2)
		return { x: Math.round(x), y: Math.round(y) };
	for (const o of draft) {
		if (o === s)
			continue;
		for (const v of edgeStops(o.x, o.w, s.w))
			if (Math.abs(v - x) < reach && (bestX === null || Math.abs(v - x) < Math.abs(bestX - x)))
				bestX = v;
		for (const v of edgeStops(o.y, o.h, s.h))
			if (Math.abs(v - y) < reach && (bestY === null || Math.abs(v - y) < Math.abs(bestY - y)))
				bestY = v;
	}
	var rx = Math.round(bestX ?? x), ry = Math.round(bestY ?? y);
	if (canTouch(draft, i, rx, ry))
		return { x: rx, y: ry };
	// Magnetically project onto the nearest edge-touching position so drags never leave a gap or overlap.
	var snapCoord = (val, minV, maxV, anchors) => {
		var c = Math.max(minV, Math.min(maxV, val));
		var chosen = c, best = reach;
		for (const a of anchors) {
			if (a >= minV && a <= maxV && Math.abs(a - c) < best) {
				best = Math.abs(a - c);
				chosen = a;
			}
		}
		return Math.round(chosen);
	};
	var bestPos = null, bestD2 = Infinity;
	for (const o of draft) {
		if (o === s)
			continue;
		var cy = snapCoord(ry, o.y - s.h + 1, o.y + o.h - 1, alignAnchors(o.y, o.h, s.h));
		var cx = snapCoord(rx, o.x - s.w + 1, o.x + o.w - 1, alignAnchors(o.x, o.w, s.w));
		for (const p of [
			{ x: o.x - s.w, y: cy },
			{ x: o.x + o.w, y: cy },
			{ x: cx, y: o.y - s.h },
			{ x: cx, y: o.y + o.h },
		]) {
			if (!canTouch(draft, i, p.x, p.y))
				continue;
			var d2 = (p.x - x) * (p.x - x) + (p.y - y) * (p.y - y);
			if (d2 < bestD2) {
				bestD2 = d2;
				bestPos = p;
			}
		}
	}
	return bestPos ?? { x: s.x, y: s.y };
}

// Commit tile `i` at (x, y), re-attaching any peers detached by moving a bridge monitor,
// and normalize draft coordinates to (0, 0) so on-screen values match applied positions.
function commitDrag(draft, i, x, y) {
	if (!draft[i] || !canTouch(draft, i, x, y))
		return null;
	var next = draft.map((d, j) => j === i ? Object.assign({}, d, { x: x, y: y }) : Object.assign({}, d));
	if (apart(next)) {
		var anchored = [next[i]];
		var rest = next.filter((_, j) => j !== i)
			.sort((a, b) => Math.hypot(a.x - next[i].x, a.y - next[i].y) - Math.hypot(b.x - next[i].x, b.y - next[i].y));
		for (const r of rest)
			snapInto(anchored, r);
	}
	if (!layoutValid(next))
		return null;
	var x0 = Math.min(...next.map(d => d.x)), y0 = Math.min(...next.map(d => d.y));
	return next.map(d => Object.assign({}, d, { x: d.x - x0, y: d.y - y0 }));
}

function normalizePlaces(draft) {
	if (draft.length === 0)
		return {};
	var x0 = Math.min(...draft.map(d => d.x)), y0 = Math.min(...draft.map(d => d.y));
	var places = {};
	for (const d of draft)
		places[d.output] = (d.x - x0) + "x" + (d.y - y0);
	return places;
}

// Reflow active monitors around `targetOutput` when its scale/mode/transform changes,
// propagating shifts along original touching neighbors to eliminate gaps and overlaps.
function reflowLayout(monitors, targetOutput, change) {
	var active = (monitors ?? []).filter(m => isActiveMonitor(m));
	if (active.length < 2)
		return null;
	var rects = active.map(m => {
		var out = displayOutput(m);
		var oldSz = logicalSize(m);
		var newSz = out === targetOutput ? logicalSize(m, change) : oldSz;
		return { output: out, x: m.x, y: m.y, w: newSz.w, h: newSz.h, origX: m.x, origY: m.y, oldW: oldSz.w, oldH: oldSz.h };
	});
	var target = rects.find(r => r.output === targetOutput);
	if (!target || (target.w === target.oldW && target.h === target.oldH))
		return null;
	var origBox = r => ({ x: r.origX, y: r.origY, w: r.oldW, h: r.oldH });
	var centerDist = (a, b) => Math.hypot(
		(a.origX + a.oldW / 2) - (b.origX + b.oldW / 2),
		(a.origY + a.oldH / 2) - (b.origY + b.oldH / 2)
	);
	var placed = [target];
	var remaining = rects.filter(r => r !== target);
	while (remaining.length > 0) {
		// Prefer the closest peer that originally touched an already-placed monitor so
		// multi-monitor chains (including L-shaped 3+ layouts) propagate cleanly.
		var bestIdx = -1, bestAnchor = null, bestTouched = false, bestDist = Infinity;
		for (var i = 0; i < remaining.length; i++) {
			var p = remaining[i];
			for (const a of placed) {
				var touches = touching(origBox(p), origBox(a));
				if (bestTouched && !touches)
					continue;
				var d = centerDist(p, a);
				if ((touches && !bestTouched) || d < bestDist) {
					bestTouched = touches;
					bestDist = d;
					bestIdx = i;
					bestAnchor = a;
				}
			}
		}
		var peer = remaining.splice(bestIdx, 1)[0];
		var sx = shiftAxis(peer.origX, bestAnchor.origX, bestAnchor.oldW, bestAnchor.x, bestAnchor.w);
		var sy = shiftAxis(peer.origY, bestAnchor.origY, bestAnchor.oldH, bestAnchor.y, bestAnchor.h);
		snapInto(placed, Object.assign({}, peer, { x: sx, y: sy }));
	}
	return layoutValid(placed) ? normalizePlaces(placed) : null;
}

function applyPlaces(savedDisplays, places) {
	var keys = Object.keys(places).sort();
	var layout = {};
	for (const o of keys)
		layout[o] = places[o];
	var next = deleteDisplayFields(savedDisplays, keys, ["position"]);
	next[layoutKey(keys)] = layout;
	return next;
}

// Power profiles eligible for switching right now: Performance is excluded on battery
// (matching laptop EC/Fn+Q behavior) and whenever PPD reports thermal/lap degradation.
function powerProfileOrder(hasPerformance, batteryPresent, plugged, degraded) {
	var canPerf = !!hasPerformance && (!batteryPresent || !!plugged) && !degraded;
	return canPerf ? ["power-saver", "balanced", "performance"] : ["power-saver", "balanced"];
}

function nextPowerProfile(current, order) {
	if (!Array.isArray(order) || order.length < 2)
		return current || "";
	var i = order.indexOf(current);
	return order[(i + 1) % order.length];
}

// --- Quick Apps (special workspaces) -----------------------------------------

function quickAppKeyConflict(data, name, key) {
	var norm = String(key || "").toUpperCase();
	if ((data?.reserved ?? []).includes(norm))
		return "SUPER+SHIFT+" + norm + " is reserved";
	var taken = (data?.specials ?? []).find(s => s.name !== name && String(s.key || "").toUpperCase() === norm);
	return taken ? "Used by " + taken.title : "";
}

function updateFreeKeys(freeKeys, addKey, removeKey) {
	var free = (freeKeys ?? []).filter(k => k !== removeKey);
	if (addKey && addKey !== removeKey && !free.includes(addKey))
		free.push(addKey);
	return free.sort();
}

function quickAppWithKey(data, name, nextKey) {
	if (!data || !Array.isArray(data.specials))
		return data;
	var norm = String(nextKey || "").toUpperCase();
	var oldKey = "";
	var specials = data.specials.map(s => {
		if (s.name !== name)
			return s;
		oldKey = String(s.key || "").toUpperCase();
		return Object.assign({}, s, { key: norm });
	});
	return Object.assign({}, data, { specials: specials, freeKeys: updateFreeKeys(data.freeKeys, oldKey, norm) });
}

function quickAppWithApp(data, name, appName) {
	if (!data || !Array.isArray(data.specials))
		return data;
	return Object.assign({}, data, {
		specials: data.specials.map(x => x.name === name ? Object.assign({}, x, { app: appName }) : x)
	});
}

function quickAppWithout(data, name) {
	if (!data || !Array.isArray(data.specials))
		return data;
	var removed = data.specials.find(s => s.name === name);
	if (!removed)
		return data;
	var oldKey = String(removed.key || "").toUpperCase();
	return Object.assign({}, data, {
		specials: data.specials.filter(s => s.name !== name),
		freeKeys: updateFreeKeys(data.freeKeys, oldKey, "")
	});
}
