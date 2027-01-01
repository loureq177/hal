.pragma library

// What the launcher's search does with the text typed: matching names (the
// apps, the actions and the keys) and plain arithmetic.

/**
 * @typedef {[string | null | undefined, number]} WeightedField
 *
 * @typedef {{
 *   cmd: string,
 *   args: string[],
 *   argv: string[],
 *   terminal: boolean,
 *   afterClose: boolean,
 *   powerAction: string,
 *   confirm: string,
 *   display: string
 * }} SlashCommand
 */

// Optimal String Alignment (Damerau-Levenshtein) distance between query `a` and any prefix of `b`.
/**
 * @param {string} a
 * @param {string} b
 * @param {number} maxDist
 * @returns {number}
 */
function _prefixEditDist(a, b, maxDist) {
	var m = a.length, n = b.length;
	if (m === 0)
		return 0;
	if (n === 0 || m - n > maxDist)
		return maxDist + 1;
	var cols = Math.min(n, m + maxDist);
	var prev2 = new Array(cols + 1);
	var prev = new Array(cols + 1);
	var curr = new Array(cols + 1);
	for (var j = 0; j <= cols; j++)
		prev[j] = j;
	for (var i = 1; i <= m; i++) {
		curr[0] = i;
		var rowMin = i;
		var ai = a.charCodeAt(i - 1);
		for (var k = 1; k <= cols; k++) {
			var cost = ai === b.charCodeAt(k - 1) ? 0 : 1;
			var v = Math.min(prev[k] + 1, curr[k - 1] + 1, prev[k - 1] + cost);
			if (i > 1 && k > 1 && ai === b.charCodeAt(k - 2) && a.charCodeAt(i - 2) === b.charCodeAt(k - 1)) {
				var tr = prev2[k - 2] + 1;
				if (tr < v)
					v = tr;
			}
			curr[k] = v;
			if (v < rowMin)
				rowMin = v;
		}
		if (rowMin > maxDist)
			return maxDist + 1;
		var tmp = prev2;
		prev2 = prev;
		prev = curr;
		curr = tmp;
	}
	var best = maxDist + 1;
	var minPrefix = Math.max(1, m - maxDist);
	for (var p = minPrefix; p <= cols; p++) {
		if (prev[p] < best)
			best = prev[p];
	}
	return best;
}

/**
 * @param {string} a
 * @param {string} b
 * @returns {number}
 */
function _commonPrefix(a, b) {
	var n = Math.min(a.length, b.length), i = 0;
	while (i < n && a.charCodeAt(i) === b.charCodeAt(i))
		i++;
	return i;
}

// Fold accents/diacritics (incl. Polish ł/Ł) so queries match across Latin locales.
/**
 * @param {string | null | undefined} text
 * @returns {string}
 */
function _fold(text) {
	return String(text || "").toLowerCase().replace(/ł/g, "l").normalize("NFD").replace(/[\u0300-\u036f]/g, "");
}

// Word-boundary-aware fuzzy subsequence (fzy/VS Code style) for acronyms and compact typos ("gcal", "scrnsht").
/**
 * @param {string} text
 * @param {string} ql
 * @returns {number}
 */
function _fuzzySubseq(text, ql) {
	var m = ql.length, n = text.length;
	if (m < 2 || m > n)
		return -1;
	var qi = 0, prev = -1, gaps = 0, boundaryHits = 0;
	for (var i = 0; i < n && qi < m; i++) {
		if (text.charCodeAt(i) === ql.charCodeAt(qi)) {
			if (i === 0 || /[^a-z0-9]/.test(text[i - 1]))
				boundaryHits++;
			if (prev !== -1 && i > prev + 1)
				gaps += i - prev - 1;
			prev = i;
			qi++;
		}
	}
	if (qi < m)
		return -1;
	if (gaps > m && boundaryHits < Math.min(2, m))
		return -1;
	return gaps * 0.05 - boundaryHits * 0.1;
}

/**
 * @param {ReadonlyArray<string>} words
 * @param {string} t
 * @param {boolean} allowTwoCharSubstr
 * @returns {number}
 */
function _tokenWordScore(words, t, allowTwoCharSubstr) {
	var best = -1;
	var maxDist = t.length >= 7 ? 2 : t.length >= 4 ? 1 : 0;
	for (var i = 0; i < words.length; i++) {
		var w = words[i];
		var s = -1;
		if (w === t)
			s = 0;
		else if (w.startsWith(t))
			s = 1;
		else if ((allowTwoCharSubstr ? t.length >= 2 : t.length >= 3) && w.includes(t))
			s = 2;
		else if (maxDist > 0) {
			var headOk = w[0] === t[0] || (w.length > 1 && w[0] === t[1] && w[1] === t[0]);
			var cp = _commonPrefix(t, w);
			// Prefix edit-distance against a longer word requires sharing >=2 leading chars (or
			// initial transposition) so "smile" matches "smiling" without matching "silence".
			var prefixOk = w.length <= t.length || cp >= 2 || (w.length > 1 && w[0] === t[1] && w[1] === t[0]);
			if (headOk && prefixOk) {
				var d = _prefixEditDist(t, w, maxDist);
				if (d <= maxDist)
					s = 2 + d + (1 - cp / t.length) * 0.9;
			}
		}
		if (s !== -1 && (best === -1 || s < best)) {
			best = s;
			if (best === 0)
				return 0;
		}
	}
	return best;
}

// How well ql (lowercase) matches text: 0 prefix, 1 word-start, 2 substring, 3+ fuzzy subsequence
// or Damerau-Levenshtein prefix distance (typos & inflections); -1 when it does not match.
/**
 * @param {string | null | undefined} text
 * @param {string | null | undefined} ql
 * @returns {number}
 */
function fieldScore(text, ql) {
	var h = _fold(text);
	var q = _fold(ql);
	if (h === "" || q === "")
		return -1;
	var at = h.indexOf(q);
	if (at === 0)
		return 0;
	var words = h.split(/[^a-z0-9]+/).filter(w => w !== "");
	if (at > 0)
		return words.some(w => w.startsWith(q)) ? 1 : q.length > 1 ? 2 : -1;
	if (q.length < 2)
		return -1;
	var ws = _tokenWordScore(words, q, true);
	if (ws !== -1)
		return ws;
	var fz = _fuzzySubseq(h, q);
	return fz !== -1 ? 3 + Math.max(0, fz) : -1;
}

/**
 * @param {ReadonlyArray<WeightedField>} fields
 * @param {string} ql
 * @returns {number}
 */
function _matchSingle(fields, ql) {
	for (var i = 0; i < fields.length; i++) {
		if (ql.length === 1 && fields[i][1] > 0)
			continue;
		var s = fieldScore(fields[i][0], ql);
		if (s !== -1)
			return fields[i][1] + s;
	}
	return -1;
}

// How well q matches fields [[text, weight], ...]: the first match's weight plus
// its fieldScore; lower is better, -1 none, 0 when nothing is typed. Multi-word queries
// fall back to matching every word across any field ("record mic", "move ws").
/**
 * @param {ReadonlyArray<WeightedField>} fields
 * @param {string | null | undefined} q
 * @returns {number}
 */
function matchScore(fields, q) {
	var ql = (q || "").toLowerCase().trim();
	if (ql === "")
		return 0;
	var direct = _matchSingle(fields, ql);
	if (direct !== -1 || ql.indexOf(" ") === -1)
		return direct;
	var words = ql.split(/\s+/);
	var total = 1;
	for (var i = 0; i < words.length; i++) {
		var s = _matchSingle(fields, words[i]);
		if (s === -1)
			return -1;
		total += s;
	}
	return total;
}

// Emoji keyword search: exact word (0), prefix (1), substring >=3 chars (2), Damerau-Levenshtein
// prefix distance (3+ with common-prefix tie-break: "smile"->"smiling", "smiel"->"smile", "write"->"writing").
// Folds accents/diacritics and searches every token across the full description.
/**
 * @param {string | null | undefined} keywords
 * @param {string | null | undefined} q
 * @returns {number}
 */
function emojiScore(keywords, q) {
	var ql = _fold(q).trim();
	if (ql === "")
		return 0;
	var hay = _fold(keywords);
	var words = hay.split(/[^a-z0-9]+/).filter(w => w !== "");
	if (words.length === 0)
		return -1;
	var tokens = ql.split(/[^a-z0-9]+/).filter(t => t !== "");
	if (tokens.length === 0)
		return -1;
	var total = 0;
	for (var i = 0; i < tokens.length; i++) {
		var s = _tokenWordScore(words, tokens[i], false);
		if (s === -1)
			return -1;
		total += s;
	}
	return total;
}

// The items that score (scoreOf(item) !== -1), best first; equals by `tie`,
// or else in their own order (V4's sort is not stable).
/**
 * @template T
 * @param {ReadonlyArray<T>} items
 * @param {(item: T) => number} scoreOf
 * @param {(a: T, b: T) => number} [tie]
 * @returns {T[]}
 */
function rank(items, scoreOf, tie) {
	/** @type {Array<{ score: number, order: number, item: T }>} */
	var scored = [];
	for (var i = 0; i < items.length; i++) {
		var s = scoreOf(items[i]);
		if (s !== -1)
			scored.push({ score: s, order: i, item: items[i] });
	}
	scored.sort((a, b) => a.score - b.score || (tie ? tie(a.item, b.item) : 0) || a.order - b.order);
	return scored.map(x => x.item);
}

// A desktop entry: its name, then what kind of app it is, its keywords, its
// id and its comment.
/**
 * @param {{ name?: string, genericName?: string, keywords?: string[], id?: string, comment?: string }} entry
 * @param {string | null | undefined} q
 * @returns {number}
 */
function appScore(entry, q) {
	return matchScore([
		[entry.name, 0],
		[entry.genericName, 3],
		[(entry.keywords || []).join(" "), 6],
		[entry.id, 9],
		[entry.comment, 12]
	], q);
}

// A special workspace or a command, on appScore's scale: its name/CLI id, then its
// description and its keywords.
/**
 * @param {{ label?: string, cmd?: string, subtitle?: string, keywords?: string }} item
 * @param {string | null | undefined} q
 * @returns {number}
 */
function itemScore(item, q) {
	return matchScore([[item.label, 0], [item.cmd || "", 0], [item.subtitle, 3], [item.keywords, 6]], q);
}

// A setting: every word typed matches somewhere ("blur passes"), the best fields first;
// `desc` also looks in what it does. Curated settings rank ahead of raw Advanced options.
/**
 * @param {{ label?: string, name?: string, group?: string, desc?: string, keywords?: string, section?: string }} e
 * @param {string} q
 * @param {boolean} desc
 * @returns {number}
 */
function settingScore(e, q, desc) {
	var total = 0;
	for (const word of q.trim().split(/\s+/)) {
		var s = matchScore([[e.label, 0], [e.name, 3], [e.group, 5], [desc ? e.desc : "", 8], [e.keywords || "", 8]], word);
		if (s === -1)
			return -1;
		total += s;
	}
	return e.section === "advanced" ? total + 8 : total;
}

// What a formula may call, by the name it is typed with.
/** @type {Record<string, string>} */
var functions = {
	sqrt: "Math.sqrt", cbrt: "Math.cbrt", abs: "Math.abs", round: "Math.round", floor: "Math.floor", ceil: "Math.ceil",
	sin: "Math.sin", cos: "Math.cos", tan: "Math.tan", asin: "Math.asin", acos: "Math.acos", atan: "Math.atan",
	ln: "Math.log", log: "Math.log10", log2: "Math.log2", exp: "Math.exp", pi: "Math.PI", e: "Math.E"
};

// "2+2", "15% * 80", "1,5 x 4", "sqrt(2)", "2 pi", "1e5", "= 42", "= pi": arithmetic
// and the functions above, at once, or null.
/**
 * @param {string | null | undefined} raw
 * @returns {string | null}
 */
function calculate(raw) {
	var s = (raw || "").trim();
	var explicit = s.startsWith("=");
	if (explicit)
		s = s.substring(1).trim();
	if (s === "")
		return null;
	if (!/^[0-9a-z+\-*/^().,% ÷]+$/i.test(s))
		return null;
	s = s.replace(/(\d),(\d)/g, "$1.$2");
	if (s.indexOf(",") !== -1)
		return null;
	s = s.replace(/÷/g, "/").replace(/(\d)\s*[xX]\s*(?=[\d(])/g, "$1*");
	// Protect scientific-notation literals (1e5, 1.5e-3) before identifier lookup and implicit multiply.
	/** @type {string[]} */
	var sci = [];
	s = s.replace(/(^|[^a-z0-9_.])((?:\d+(?:\.\d*)?|\.\d+)[eE][+-]?\d+)(?![a-z0-9_.])/g, /** @type {(...args: string[]) => string} */ ((_, pre, num) => {
		sci.push(num);
		return pre + "@" + (sci.length - 1) + ";";
	}));
	// Words only of the list: "sqrt", "log2", not a name of an app.
	var words = s.match(/[a-z][a-z0-9]*/gi) ?? [];
	if (words.some(w => !(w.toLowerCase() in functions)))
		return null;
	// "2pi", "2 sqrt(2)", "(1+1)(2)": side by side is times (keep identifiers like log2 intact).
	s = s.replace(/([a-z][a-z0-9]*)|(\d|\)|@\d+;)\s*(?=[a-z(@])/gi, /** @type {(...args: string[]) => string} */ ((m, id, lhs) => id ? id : lhs + "*"));
	if (!explicit && sci.length === 0 && !/[+\-*/^%(]/.test(s))
		return null;
	s = s.replace(/[a-z][a-z0-9]*/gi, w => functions[w.toLowerCase()]);
	s = s.replace(/@(\d+);/g, /** @type {(...args: string[]) => string} */ ((_, i) => sci[Number(i)]));
	s = s.replace(/\^/g, "**");
	s = s.replace(/(\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)%/g, "($1/100)");

	try {
		var res = new Function("return (" + s + ")")();
		if (typeof res === "number" && isFinite(res)) {
			if (res !== 0 && (Math.abs(res) < 1e-6 || Math.abs(res) >= 1e12))
				return String(Number(res.toPrecision(10)));
			return String(Math.round(res * 1e10) / 1e10);
		}
	} catch (e) {
		return null;
	}
	return null;
}

/** @type {Record<string, number>} */
var DURATION_UNITS = {
	h: 3600, hr: 3600, hrs: 3600, hour: 3600, hours: 3600,
	m: 60, min: 60, mins: 60, minute: 60, minutes: 60,
	s: 1, sec: 1, secs: 1, second: 1, seconds: 1
};
var DURATION_CHUNK_RE = /(\d+)([a-z]*)/g;
var WORD_RE = /\S+/g;
/** @type {Record<string, number>} */
var FOCUS_SUBCOMMANDS = { status: 1, on: 1, off: 1, toggle: 1, goal: 1, dim: 1, wallpaper: 1, blocked: 1 };
/** @type {Record<string, number>} */
var TIMER_SUBCOMMANDS = { status: 1, stop: 1, off: 1, set: 1 };

/**
 * @param {string} low
 * @param {number} prevUnit
 * @returns {{ secs: number, unit: number, hadBare: boolean } | null}
 */
function _parseDurationChunk(low, prevUnit) {
	if (!/^(?:\d+[a-z]+)+(?:\d+)?$/.test(low))
		return null;
	var secs = 0, unit = prevUnit, hadBare = false;
	DURATION_CHUNK_RE.lastIndex = 0;
	var m;
	while ((m = DURATION_CHUNK_RE.exec(low)) !== null) {
		var n = parseInt(m[1], 10);
		var rawUnit = m[2];
		var mult;
		if (rawUnit !== "") {
			mult = DURATION_UNITS[rawUnit];
			if (!mult)
				return null;
		} else {
			if (unit === 1)
				return null;
			mult = unit === 60 ? 1 : 60;
			hadBare = true;
		}
		secs += n * mult;
		unit = mult;
	}
	return { secs: secs, unit: unit, hadBare: hadBare };
}

// Leading duration tokens ("25", "15 min", "1h 30", "2m30", "90 sec") plus optional trailing label.
/**
 * @param {string | null | undefined} text
 * @returns {{ secs: number, rest: string, ok: boolean }}
 */
function parseDurationPrefix(text) {
	var s = (text || "").trim();
	if (s === "")
		return { secs: 0, rest: "", ok: true };
	/** @type {Array<{ text: string, start: number }>} */
	var tokens = [];
	WORD_RE.lastIndex = 0;
	var wm;
	while ((wm = WORD_RE.exec(s)) !== null)
		tokens.push({ text: wm[0], start: wm.index });
	var secs = 0, prevUnit = 0, hadBare = false, i = 0;
	while (i < tokens.length) {
		var low = tokens[i].text.toLowerCase();
		if (/^\d+$/.test(low)) {
			if (i + 1 < tokens.length && DURATION_UNITS[tokens[i + 1].text.toLowerCase()]) {
				var uMult = DURATION_UNITS[tokens[i + 1].text.toLowerCase()];
				secs += parseInt(low, 10) * uMult;
				prevUnit = uMult;
				i += 2;
				continue;
			}
			if (hadBare || prevUnit === 1)
				return { secs: 0, rest: "", ok: false };
			var bMult = prevUnit === 60 ? 1 : 60;
			secs += parseInt(low, 10) * bMult;
			prevUnit = bMult;
			hadBare = true;
			i += 1;
			if (i < tokens.length && /^\d+$/.test(tokens[i].text))
				return { secs: 0, rest: "", ok: false };
			break;
		}
		var chunk = _parseDurationChunk(low, prevUnit);
		if (chunk !== null) {
			secs += chunk.secs;
			prevUnit = chunk.unit;
			hadBare = chunk.hadBare;
			i += 1;
			if (hadBare) {
				if (i < tokens.length && /^\d+$/.test(tokens[i].text))
					return { secs: 0, rest: "", ok: false };
				break;
			}
			continue;
		}
		break;
	}
	if (i > 0 && secs <= 0)
		return { secs: 0, rest: "", ok: false };
	var rest = i < tokens.length ? s.slice(tokens[i].start).trim() : "";
	return { secs: secs, rest: rest, ok: true };
}

// "25", "15 min", "1h 30", "2m30", "90 sec": seconds, or 0.
/**
 * @param {string | null | undefined} text
 * @returns {number}
 */
function parseDurationSeconds(text) {
	var r = parseDurationPrefix(text);
	return r.ok && r.rest === "" ? r.secs : 0;
}

// "timer 25", "/timer 1h 30 Roast", "timer 2m30 Tea": { secs, name } or null.
/**
 * @param {string | null | undefined} raw
 * @returns {{ secs: number, name: string } | null}
 */
function parseTimer(raw) {
	var m = /^\/?timer\s+(.+)$/i.exec((raw || "").trim());
	if (!m)
		return null;
	var body = m[1].trim();
	var head = body.split(/\s+/)[0].toLowerCase();
	if (TIMER_SUBCOMMANDS[head])
		return null;
	var r = parseDurationPrefix(body);
	return r.ok && r.secs > 0 ? { secs: r.secs, name: r.rest } : null;
}

// "focus 25", "/focus 25m Ship PR", "focus Write docs": { secs, goal } or null.
/**
 * @param {string | null | undefined} raw
 * @returns {{ secs: number, goal: string } | null}
 */
function parseFocus(raw) {
	var m = /^\/?focus\s+(.+)$/i.exec((raw || "").trim());
	if (!m)
		return null;
	var body = m[1].trim();
	var head = body.split(/\s+/)[0].toLowerCase();
	if (FOCUS_SUBCOMMANDS[head])
		return null;
	var r = parseDurationPrefix(body);
	return r.ok && (r.secs > 0 || r.rest !== "") ? { secs: r.secs, goal: r.rest } : null;
}

// "timer 25", "/timer 1h 30", "timer 2m30", "timer 90s": seconds, or 0.
/**
 * @param {string | null | undefined} raw
 * @returns {number}
 */
function timerSeconds(raw) {
	var t = parseTimer(raw);
	return t ? t.secs : 0;
}

// "focus 15 min", "/focus 1h 30", "focus 25", "focus 90s": seconds, or 0.
/**
 * @param {string | null | undefined} raw
 * @returns {number}
 */
function focusSeconds(raw) {
	var f = parseFocus(raw);
	return f ? f.secs : 0;
}

/**
 * @param {number} secs
 * @returns {string}
 */
function spokenDuration(secs) {
	var h = Math.floor(secs / 3600), m = Math.floor(secs / 60) % 60, s = secs % 60;
	return [h ? h + " h" : "", m ? m + " min" : "", s ? s + " s" : ""].filter(x => x).join(" ");
}

/** @type {Record<string, number>} */
var SLASH_TERMINAL_COMMANDS = { update: 1, cleanup: 1, clean: 1, health: 1, state: 1, help: 1 };
/** @type {Record<string, number>} */
var SLASH_AFTER_CLOSE_COMMANDS = { screenshot: 1, ocr: 1, capture: 1 };
/** @type {Record<string, number>} */
var DESTRUCTIVE_POWER = { suspend: 1, logout: 1, reboot: 1, poweroff: 1 };
var SLASH_TOKEN_RE = /"((?:\\.|[^"\\])*)"|'([^']*)'|((?:\\.|[^\s"'\\])+)/g;

/**
 * @param {string} text
 * @returns {string[]}
 */
function tokenizeSlash(text) {
	var tokens = [], m;
	SLASH_TOKEN_RE.lastIndex = 0;
	while ((m = SLASH_TOKEN_RE.exec(text)) !== null)
		tokens.push(m[2] !== undefined ? m[2] : (m[1] !== undefined ? m[1] : m[3]).replace(/\\(.)/g, "$1"));
	return tokens;
}

// Parses a launcher "/<cmd> [args...]" query against the CLI command map from `hal _complete commands`.
/**
 * @param {string | null | undefined} raw
 * @param {Record<string, unknown> | null | undefined} cliCommands
 * @returns {SlashCommand | null}
 */
function parseSlashCommand(raw, cliCommands) {
	var trimmed = (raw || "").trim();
	if (!trimmed.startsWith("/"))
		return null;
	var tokens = tokenizeSlash(trimmed.slice(1));
	if (tokens.length === 0)
		return null;
	var cmd = tokens[0].toLowerCase();
	if (!cliCommands || !cliCommands[cmd])
		return null;
	var args = tokens.slice(1);
	var sub = args.length > 0 ? args[0].toLowerCase() : "";
	var terminal = !!SLASH_TERMINAL_COMMANDS[cmd]
		|| (cmd === "debug" && (sub === "log" || sub === "scan"))
		|| (cmd === "cloud" && (sub === "add" || sub === "client"))
		|| (cmd === "sys" && sub !== "reload");
	var powerAction = cmd === "power" && args.length === 1 && (sub === "lock" || !!DESTRUCTIVE_POWER[sub]) ? sub : "";
	var confirm = cmd === "power" && DESTRUCTIVE_POWER[sub] ? sub : "";
	var argv = [cmd].concat(args);
	if (confirm !== "" && powerAction === "" && argv.indexOf("--confirm") === -1)
		argv.push("--confirm");
	return {
		cmd: cmd,
		args: args,
		argv: argv,
		terminal: terminal,
		afterClose: !!SLASH_AFTER_CLOSE_COMMANDS[cmd],
		powerAction: powerAction,
		confirm: confirm,
		display: "hal " + [cmd].concat(args).join(" ")
	};
}

// Builds `fd` argv for home file search: respects .gitignore, stays off hidden paths
// unless a token starts with ".", and chains multi-word queries with --and=.
/**
 * @param {ReadonlyArray<string> | null | undefined} words
 * @param {string} home
 * @param {ReadonlyArray<string> | null | undefined} [skipped]
 * @returns {string[]}
 */
function fdArgs(words, home, skipped) {
	if (!words || words.length === 0)
		return [];
	var cmd = ["fd", "--base-directory", home, "--one-file-system", "--full-path", "--fixed-strings", "--ignore-case", "--max-results", "1000"];
	if (words.some(w => w.startsWith(".")))
		cmd.push("--hidden");
	for (var i = 0; i < (skipped || []).length; i++)
		cmd.push("--exclude", (/** @type {ReadonlyArray<string>} */ (skipped))[i]);
	for (var j = 1; j < words.length; j++)
		cmd.push("--and=" + words[j]);
	cmd.push("--", words[0]);
	return cmd;
}
