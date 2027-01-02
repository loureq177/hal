#!/usr/bin/env node
// Unit tests for Quickshell JS modules (Search.js, WeatherModel.js, SettingsModel.js, AudioModel.js, BatteryModel.js, DebugLogModel.js, LockHudModel.js, Input.js, CommandQueue.js, LauncherKeys.js).
// Zero external dependencies: uses Node's built-in assert + vm to evaluate QML JS libraries.

import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const repo = path.resolve(process.argv[2] || ".");
const qs = path.join(repo, "home/.config/quickshell");

function loadQmlJs(relPath, globals = {}) {
	const full = path.join(qs, relPath);
	const raw = fs.readFileSync(full, "utf8");
	// Strip QML ".pragma library" directive while preserving line numbers.
	const source = raw.replace(/^\.pragma .*$/m, "");
	const ctx = vm.createContext({ Math, Date, JSON, String, Number, Array, Object, RegExp, parseFloat, isNaN, isFinite, ...globals });
	vm.runInContext(source, ctx, { filename: relPath });
	return ctx;
}

const same = (a, b) => assert.deepEqual(JSON.parse(JSON.stringify(a)), b);

let passed = 0;
function test(name, fn) {
	fn();
	passed++;
}

// --- Search.js ---------------------------------------------------------------
const Search = loadQmlJs("Search.js");

test("Search.fieldScore handles prefix, word boundary, substring, Unicode letters, and 1-char rule", () => {
	assert.equal(Search.fieldScore("Firefox", "fire"), 0);
	assert.equal(Search.fieldScore("Web Browser", "bro"), 1);
	assert.equal(Search.fieldScore("Café résumé", "rés"), 1);
	assert.equal(Search.fieldScore("Firefox", "fox"), 2);
	// Single-letter queries match prefix or word start, never middle substring.
	assert.equal(Search.fieldScore("Firefox", "f"), 0);
	assert.equal(Search.fieldScore("Web Browser", "b"), 1);
	assert.equal(Search.fieldScore("Firefox", "x"), -1);
	assert.equal(Search.fieldScore("", "a"), -1);
	assert.equal(Search.fieldScore("Firefox", ""), -1);
});

test("Search.matchScore respects field weights, single-letter name-only filter, and multi-word queries", () => {
	const fields = [["Ghostty", 0], ["Terminal Emulator", 3], ["shell console", 6]];
	assert.equal(Search.matchScore(fields, ""), 0);
	assert.equal(Search.matchScore(fields, "g"), 0);
	assert.equal(Search.matchScore(fields, "t"), -1); // 1-char ignores weight > 0
	assert.equal(Search.matchScore(fields, "term"), 3);
	assert.equal(Search.matchScore(fields, "con"), 7); // weight 6 + word-start 1
	assert.ok(Search.matchScore([["Record screen", 0], ["microphone audio", 6]], "record mic") > 0);
	assert.equal(Search.matchScore([["Record screen", 0], ["microphone audio", 6]], "record missing"), -1);
	assert.ok(Search.fieldScore("smiling face", "smile") >= 0);
});

test("Search.emojiScore matches exact, prefix, Damerau-Levenshtein typos/inflections, and avoids 2-char noise", () => {
	assert.equal(Search.emojiScore("grinning face smile happy", "smile"), 0);
	assert.ok(Search.emojiScore("slightly_smiling_face slightly smiling face", "smile") > 0);
	assert.ok(Search.emojiScore("grinning face smile happy", "smiel") > 0);
	assert.ok(Search.emojiScore("writing_hand writing hand", "write") < Search.emojiScore("white_heart white heart", "write"));
	assert.equal(Search.emojiScore("ok_hand ok hand", "ok"), 0);
	assert.equal(Search.emojiScore("broken_heart broken heart", "ok"), -1);
	assert.ok(Search.emojiScore("smile_cat grinning cat with smiling eyes", "cat smile") >= 0);
	assert.equal(Search.emojiScore("slightly smiling face", "cat smile"), -1);
	// Fuzzy subsequence & typo tolerance in fieldScore too.
	assert.ok(Search.fieldScore("Google Calendar", "gcal") >= 3);
	assert.ok(Search.fieldScore("Bluetooth", "bluetoth") >= 3);
	// "care" matches "Battery care" as a strong word-start (score 1), beating weak fuzzy command matches.
	assert.equal(Search.fieldScore("Battery care", "care"), 1);
	assert.ok(Search.fieldScore("Battery care", "care") < Search.fieldScore("Color picker", "care") || Search.fieldScore("Color picker", "care") === -1);
	// Unicode diacritic folding works across Latin locales (including non-NFD Polish ł/Ł).
	assert.equal(Search.fieldScore("Überblick", "uber"), 0);
	assert.equal(Search.fieldScore("Głośno", "glosno"), 0);
	assert.equal(Search.emojiScore("flag: São Tomé & Príncipe", "sao tome"), 0);
	// "smile" does not false-match unrelated longer words like "silence".
	assert.equal(Search.emojiScore("shushing face silence shushing_face quiet", "smile"), -1);
});

test("Search.emojiScore full-text description search over emojis.json for 'haha' and 'smile'", () => {
	const emojis = JSON.parse(fs.readFileSync(path.join(qs, "emojis.json"), "utf8"));

	const hahaHits = new Set(emojis.filter((it) => Search.emojiScore(it.k, "haha") !== -1).map((it) => it.e));
	const hahaInDesc = emojis.filter((it) => String(it.k || "").toLowerCase().includes("haha")).map((it) => it.e);
	assert.ok(hahaInDesc.length >= 5, "expected multiple laughing emojis with 'haha' in description");
	for (const e of hahaInDesc)
		assert.ok(hahaHits.has(e), `emoji ${e} has 'haha' in description but was missed`);
	for (const e of ["😃", "😄", "😆", "😂", "🤣"])
		assert.ok(hahaHits.has(e), `expected laughing emoji ${e} in 'haha' results`);

	const smileHits = new Set(emojis.filter((it) => Search.emojiScore(it.k, "smile") !== -1).map((it) => it.e));
	const smileInDesc = emojis.filter((it) => /\bsmil(e|ey|ing)/i.test(String(it.k || ""))).map((it) => it.e);
	assert.ok(smileInDesc.length >= 15, "expected smiling emojis in emojis.json");
	for (const e of smileInDesc)
		assert.ok(smileHits.has(e), `emoji ${e} has smile/smiling in description but was missed`);
	for (const e of ["😀", "😃", "😄", "😊", "🙂", "😁", "😅", "😸"])
		assert.ok(smileHits.has(e), `expected smiling emoji ${e} in 'smile' results`);
	assert.ok(!smileHits.has("🤫"), "shushing/silence emoji should not match 'smile'");
});

test("Search.rank preserves stable ordering and tie-breakers", () => {
	const items = [
		{ name: "Beta", freq: 1 },
		{ name: "Alpha", freq: 5 },
		{ name: "Gamma", freq: 5 },
		{ name: "Other", freq: 99 },
	];
	const ranked = Search.rank(
		items,
		(x) => (x.name === "Other" ? -1 : 1),
		(a, b) => b.freq - a.freq
	);
	same(
		ranked.map((x) => x.name),
		["Alpha", "Gamma", "Beta"]
	);
});

test("Search.appScore and itemScore prioritize name/label over metadata and keep 1-char focused", () => {
	const ghostty = { name: "Ghostty", genericName: "Terminal Emulator", keywords: ["shell", "zsh"], id: "com.mitchellh.ghostty", comment: "Fast terminal" };
	const code = { name: "Code", genericName: "Text Editor", keywords: ["ghost", "ide"], id: "code.desktop", comment: "Editor" };
	assert.equal(Search.appScore(ghostty, "ghost"), 0);
	assert.ok(Search.appScore(ghostty, "ghost") < Search.appScore(code, "ghost"));
	assert.equal(Search.appScore(ghostty, "t"), -1); // 1-char ignores genericName/keywords
	assert.ok(Search.appScore(ghostty, "term") >= 3);
	assert.equal(Search.appScore(ghostty, "nonexistent"), -1);

	const sound = { label: "Sound", subtitle: "Volume and media", keywords: "audio speaker" };
	const focus = { label: "Focus", subtitle: "Hold notifications", keywords: "sound dnd" };
	assert.equal(Search.itemScore(sound, "sound"), 0);
	assert.ok(Search.itemScore(sound, "sound") < Search.itemScore(focus, "sound"));
	assert.equal(Search.itemScore(sound, "a"), -1);
});

test("Search.settingScore requires all whitespace-separated words to match", () => {
	const entry = { label: "Blur passes", name: "decoration:blur:passes", group: "Look", desc: "Strength", keywords: "glass" };
	assert.ok(Search.settingScore(entry, "blur passes", true) >= 0);
	assert.equal(Search.settingScore(entry, "blur missing", true), -1);
	assert.equal(Search.settingScore(entry, "strength", false), -1);
	assert.ok(Search.settingScore(entry, "strength", true) >= 0);
	const curated = { label: "Shell font", name: "font.family", group: "Appearance › Text", section: "appearance" };
	const advanced = { label: "Font family", name: "group:groupbar:font_family", group: "Advanced › Group", section: "advanced" };
	const weakCurated = { label: "Blur", name: "decoration:blur:enabled", group: "Appearance › Effects", desc: "Frosted glass behind fonts", section: "appearance" };
	assert.ok(Search.settingScore(curated, "font", true) < Search.settingScore(advanced, "font", true));
	assert.ok(Search.settingScore(advanced, "font", true) < Search.settingScore(weakCurated, "font", true));
});

test("Search.calculate evaluates arithmetic, units, functions, and rejects invalid/unsafe input", () => {
	assert.equal(Search.calculate("2+2"), "4");
	assert.equal(Search.calculate("= 10 * 5"), "50");
	assert.equal(Search.calculate("15% * 80"), "12");
	assert.equal(Search.calculate("1,5 x 4"), "6");
	assert.equal(Search.calculate("9 ÷ 3"), "3");
	assert.equal(Search.calculate("2^10"), "1024");
	assert.equal(Search.calculate("sqrt(16) + 1"), "5");
	assert.equal(Search.calculate("(1+1)(3)"), "6");
	assert.equal(Search.calculate("2 pi"), String(Math.round(2 * Math.PI * 1e10) / 1e10));
	assert.equal(Search.calculate("2 * pi"), String(Math.round(2 * Math.PI * 1e10) / 1e10));
	// Explicit '=' evaluates single values and constants; bare scientific notation evaluates directly.
	assert.equal(Search.calculate("= 42"), "42");
	assert.equal(Search.calculate("= -42"), "-42");
	assert.equal(Search.calculate("= pi"), String(Math.round(Math.PI * 1e10) / 1e10));
	assert.equal(Search.calculate("= e"), String(Math.round(Math.E * 1e10) / 1e10));
	assert.equal(Search.calculate("1e5"), "100000");
	assert.equal(Search.calculate("= 1e5"), "100000");
	assert.equal(Search.calculate("1.5e-3"), "0.0015");
	assert.equal(Search.calculate("2.5E+4"), "25000");
	assert.equal(Search.calculate("1e5 + 500"), "100500");
	assert.equal(Search.calculate("1e-12"), "1e-12");
	assert.equal(Search.calculate("2e"), String(Math.round(2 * Math.E * 1e10) / 1e10));
	assert.equal(Search.calculate("log2(8)"), "3");
	// Rejects plain words, non-expressions, division by zero, and code injection.
	assert.equal(Search.calculate("firefox"), null);
	assert.equal(Search.calculate("42"), null);
	assert.equal(Search.calculate("pi"), null);
	assert.equal(Search.calculate("="), null);
	assert.equal(Search.calculate("= foo"), null);
	assert.equal(Search.calculate("= sqrt"), null);
	assert.equal(Search.calculate("1e5e2"), null);
	assert.equal(Search.calculate("1/0"), null);
	assert.equal(Search.calculate("process.exit(1)"), null);
	assert.equal(Search.calculate("1,2,3"), null);
});

test("Search.parseTimer, parseFocus, and spokenDuration parse durations and optional labels consistently", () => {
	for (const [input, want] of [
		["timer 25", 1500], ["timer 15 min", 900], ["/timer 1h 30", 5400], ["timer 90s", 90],
		["timer 2m30", 150], ["timer 2min30", 150], ["timer 10m Pasta", 600], ["timer 0", 0], ["timer abc", 0],
	]) assert.equal(Search.timerSeconds(input), want);

	same(Search.parseTimer("timer 25m Pasta"), { secs: 1500, name: "Pasta" });
	same(Search.parseTimer("/timer 1h 30 Roast chicken"), { secs: 5400, name: "Roast chicken" });
	same(Search.parseTimer("timer 90s Steep tea"), { secs: 90, name: "Steep tea" });
	assert.equal(Search.parseTimer("timer stop"), null);

	for (const [input, want] of [
		["focus 15 min", 900], ["focus 15 mins", 900], ["focus 15 minute", 900], ["focus 15 minutes", 900],
		["/focus 1h 30m", 5400], ["focus 1h 30", 5400], ["focus 1 hour", 3600], ["focus 2 hours", 7200],
		["focus 90s", 90], ["focus 90 sec", 90], ["focus 25", 1500], ["focus 2 min 30", 150],
		["focus 15 foo", 900], ["focus 0", 0], ["focus", 0], ["focus abc", 0], ["focus 15 30", 0],
		["focus 30s 15", 0], ["timer 15 min", 0],
	]) assert.equal(Search.focusSeconds(input), want);

	same(Search.parseFocus("/focus 25m Ship PR"), { secs: 1500, goal: "Ship PR" });
	same(Search.parseFocus("focus Write docs"), { secs: 0, goal: "Write docs" });
	same(Search.parseFocus("focus 2nd draft"), { secs: 0, goal: "2nd draft" });
	assert.equal(Search.parseFocus("focus off"), null);
	assert.equal(Search.parseFocus("focus 15 30"), null);

	assert.equal(Search.spokenDuration(150), "2 min 30 s");
	assert.equal(Search.spokenDuration(5400), "1 h 30 min");
});

test("Search.parseSlashCommand unifies launcher / commands with hal CLI", () => {
	const cli = { theme: 1, update: 1, debug: 1, screenshot: 1, clipboard: 1, power: 1 };
	assert.equal(Search.parseSlashCommand("theme catppuccin", cli), null);
	assert.equal(Search.parseSlashCommand("/notacommand foo", cli), null);

	same(Search.parseSlashCommand("/theme catppuccin", cli), {
		cmd: "theme", args: ["catppuccin"], argv: ["theme", "catppuccin"],
		terminal: false, afterClose: false, powerAction: "", confirm: "", display: "hal theme catppuccin",
	});
	same(Search.parseSlashCommand("/update --self", cli), {
		cmd: "update", args: ["--self"], argv: ["update", "--self"],
		terminal: true, afterClose: false, powerAction: "", confirm: "", display: "hal update --self",
	});
	same(Search.parseSlashCommand("/debug log", cli), {
		cmd: "debug", args: ["log"], argv: ["debug", "log"],
		terminal: true, afterClose: false, powerAction: "", confirm: "", display: "hal debug log",
	});
	same(Search.parseSlashCommand("/debug clear", cli), {
		cmd: "debug", args: ["clear"], argv: ["debug", "clear"],
		terminal: false, afterClose: false, powerAction: "", confirm: "", display: "hal debug clear",
	});
	same(Search.parseSlashCommand("/screenshot fullscreen", cli), {
		cmd: "screenshot", args: ["fullscreen"], argv: ["screenshot", "fullscreen"],
		terminal: false, afterClose: true, powerAction: "", confirm: "", display: "hal screenshot fullscreen",
	});
	same(Search.parseSlashCommand('/clipboard copy "hello world"', cli), {
		cmd: "clipboard", args: ["copy", "hello world"], argv: ["clipboard", "copy", "hello world"],
		terminal: false, afterClose: false, powerAction: "", confirm: "", display: "hal clipboard copy hello world",
	});
	same(Search.parseSlashCommand("/power reboot", cli), {
		cmd: "power", args: ["reboot"], argv: ["power", "reboot"],
		terminal: false, afterClose: false, powerAction: "reboot", confirm: "reboot", display: "hal power reboot",
	});
	same(Search.parseSlashCommand("/power reboot --when-done", cli), {
		cmd: "power", args: ["reboot", "--when-done"], argv: ["power", "reboot", "--when-done", "--confirm"],
		terminal: false, afterClose: false, powerAction: "", confirm: "reboot", display: "hal power reboot --when-done",
	});
	assert.equal(Search.itemScore({ label: "Warm light", cmd: "nightlight", subtitle: "/nightlight", keywords: "" }, "nightlight"), 0);
});

test("Search.fdArgs respects .gitignore by default, enables --hidden only for dot tokens, and chains multi-word --and", () => {
	same(Search.fdArgs([], "/home/u", [".git"]), []);
	const plain = Search.fdArgs(["hal", "readme"], "/home/u", [".git", "node_modules"]);
	assert.ok(plain.includes("--base-directory") && plain[plain.indexOf("--base-directory") + 1] === "/home/u");
	assert.ok(!plain.includes("--hidden"), "default search must not pass --hidden");
	assert.ok(!plain.includes("--no-ignore-vcs"), "file search must respect .gitignore");
	assert.ok(plain.includes("--and=readme"), "multi-word query must chain extra words with --and=");
	assert.equal(plain[plain.length - 2], "--");
	assert.equal(plain[plain.length - 1], "hal");

	const dotted = Search.fdArgs([".zshrc", "-local"], "/home/u", []);
	assert.ok(dotted.includes("--hidden"), "dot-prefixed query should enable --hidden");
	assert.ok(!dotted.includes("--no-ignore-vcs"), "dot-prefixed query must still respect .gitignore");
	assert.ok(dotted.includes("--and=-local"), "leading-dash secondary word must stay safe with --and=");
});

// --- WeatherModel.js ---------------------------------------------------------
const Weather = loadQmlJs("WeatherModel.js");

test("WeatherModel parses nmcli Wi-Fi APs and reverse-geocoded city names", () => {
	const raw = [
		"02\\:00\\:00\\:00\\:00\\:01:92",
		"02\\:00\\:00\\:00\\:00\\:02:59",
		"02\\:00\\:00\\:00\\:00\\:01:80",
		"invalid:50",
		"",
	].join("\n");
	same(Weather.parseWifiAps(raw), [
		{ macAddress: "02:00:00:00:00:01", signalStrength: -54 },
		{ macAddress: "02:00:00:00:00:02", signalStrength: -70 },
	]);
	assert.equal(Weather.parseReverseCity({ city: "Springfield", locality: "Springfield" }), "Springfield");
	assert.equal(Weather.parseReverseCity({ address: { town: "Rivertown" } }), "Rivertown");
	assert.equal(Weather.parseReverseCity(null), "");
});

test("WeatherModel parses current, hourly, daily, high/low, and chart points", () => {
	const report = {
		current: {
			temperature_2m: 14.6,
			apparent_temperature: 13.2,
			wind_speed_10m: 11.4,
			relative_humidity_2m: 62.7,
			weather_code: 1,
			is_day: 1,
		},
		hourly: {
			time: ["2026-12-02T12:00", "2026-12-02T13:00"],
			temperature_2m: [14.1, 16.2],
			weather_code: [1, 61],
			is_day: [1, 0],
			precipitation_probability: [10, 80],
		},
		daily: {
			time: ["2026-12-02", "2026-12-03", "2026-12-04", "2026-12-05", "2026-12-06"],
			temperature_2m_max: [16.4, 10.1, 11.2, 12.3, 13.4],
			temperature_2m_min: [4.2, 1.8, 2.1, 3.3, 4.4],
			weather_code: [0, 3, 61, 71, 95],
		},
	};
	same(Weather.parseOpenMeteoCurrent(report), {
		tempNum: "15",
		feelsLike: "13°",
		wind: "11 km/h",
		humidity: "63%",
		icon: "cloud-sun",
	});
	const hourly = Weather.parseOpenMeteoHourly(report);
	assert.equal(hourly.length, 2);
	assert.equal(hourly[0].time, "Now");
	assert.equal(hourly[1].time, "13:00");
	assert.equal(hourly[1].icon, "cloud-rain");
	assert.equal(hourly[1].pop, 80);

	same(Weather.parseTodayHighLow(report), { high: "16°", low: "4°" });

	const daily = Weather.parseOpenMeteoDaily(report, "2026-12-02");
	assert.equal(daily.length, 3);
	assert.equal(daily[0].date, "2026-12-03");
	assert.equal(daily[2].date, "2026-12-05");

	// Chart points: flat temps still use minimum 3-degree spread (no NaN / div-by-zero).
	same(Weather.chartPoints([], 40, 10, 100), []);
	const pts = Weather.chartPoints([{ temp: 10 }, { temp: 10 }], 40, 10, 100);
	assert.equal(pts[0].x, 20);
	assert.equal(pts[1].x, 60);
	assert.equal(pts[0].y, 10);
	assert.equal(pts[1].y, 10);
});

test("WeatherModel builds hero stats and paints Bezier temperature charts", () => {
	same(Weather.currentStats(null), []);
	same(Weather.currentStats({ feelsLike: "13°", wind: "11 km/h", humidity: "63%" }), [
		{ label: "FEELS LIKE", value: "13°" },
		{ label: "WIND", value: "11 km/h" },
		{ label: "HUMIDITY", value: "63%" },
	]);

	const makeCtx = () => {
		const ops = [];
		const stops = [];
		const ctx = {
			fillStyle: null,
			strokeStyle: null,
			lineWidth: 0,
			reset: () => ops.push(["reset"]),
			beginPath: () => ops.push(["beginPath"]),
			moveTo: (x, y) => ops.push(["moveTo", x, y]),
			lineTo: (x, y) => ops.push(["lineTo", x, y]),
			bezierCurveTo: (...a) => ops.push(["bezier", ...a]),
			closePath: () => ops.push(["closePath"]),
			createLinearGradient: (x0, y0, x1, y1) => {
				ops.push(["grad", x0, y0, x1, y1]);
				return { addColorStop: (o, c) => stops.push([o, c]) };
			},
			fill: () => ops.push(["fill", ctx.fillStyle]),
			stroke: () => ops.push(["stroke", ctx.strokeStyle, ctx.lineWidth]),
			arc: (x, y, r) => ops.push(["arc", x, y, r]),
		};
		return { ctx, ops, stops };
	};
	const colors = { stroke: "#58a6ff", fillTop: "rgba(88,166,255,0.35)", fillBottom: "rgba(88,166,255,0)", dot: "#161b22" };

	Weather.paintChart(null, [{ x: 0, y: 0 }, { x: 10, y: 10 }], 78, 132, colors);

	const empty = makeCtx();
	Weather.paintChart(empty.ctx, [{ x: 27, y: 90 }], 78, 132, colors);
	same(empty.ops, [["reset"]]);

	const full = makeCtx();
	const pts = [{ x: 27, y: 100 }, { x: 81, y: 80 }, { x: 135, y: 120 }];
	Weather.paintChart(full.ctx, pts, 78, 132, colors);
	same(full.stops, [[0, colors.fillTop], [1, colors.fillBottom]]);
	assert.equal(full.ops.filter((o) => o[0] === "bezier").length, 4); // 2 segments for area + 2 for stroke
	same(full.ops.find((o) => o[0] === "bezier"), ["bezier", 54, 100, 54, 80, 81, 80]);
	same(full.ops.find((o) => o[0] === "stroke"), ["stroke", "#58a6ff", 2.5]);
	same(full.ops.filter((o) => o[0] === "arc"), [
		["arc", 27, 100, 4], ["arc", 27, 100, 2],
		["arc", 81, 80, 4], ["arc", 81, 80, 2],
		["arc", 135, 120, 4], ["arc", 135, 120, 2],
	]);
});

// --- ListNav.js --------------------------------------------------------------
const Qt = {
	Key_J: 74,
	Key_K: 75,
	Key_G: 71,
	Key_H: 72,
	Key_L: 76,
	Key_Q: 81,
	Key_R: 82,
	Key_E: 69,
	Key_P: 80,
	Key_Slash: 47,
	Key_Down: 100,
	Key_Up: 101,
	Key_Left: 102,
	Key_Right: 105,
	Key_Tab: 106,
	Key_Backtab: 107,
	Key_Return: 108,
	Key_Enter: 109,
	Key_Delete: 110,
	Key_Home: 111,
	Key_End: 112,
	Key_Escape: 103,
	Key_Backspace: 104,
	ShiftModifier: 1,
	ControlModifier: 2,
	AltModifier: 4,
	MetaModifier: 8,
};
const ListNav = loadQmlJs("widgets/Input.js", { Qt });
const LauncherKeys = loadQmlJs("views/launcher/LauncherKeys.js", { Qt });

test("LauncherKeys.handle dispatches vim/arrow nav, pane actions, and panel switches", () => {
	const log = [];
	const makePane = (overrides = {}) => ({
		editable: false,
		searchable: true,
		grid: false,
		rowFocused: true,
		captureKey: () => false,
		enterSearch: () => log.push("search"),
		step: (d, h) => log.push(["step", d, h]),
		stepColumn: (d, h) => log.push(["col", d, h]),
		tab: (d, h) => log.push(["tab", d, h]),
		back: () => false,
		activate: () => log.push("act"),
		resetValue: () => log.push("reset"),
		editValue: () => log.push("edit"),
		copyPath: () => log.push("copy"),
		removeValue: () => log.push("remove"),
		...overrides,
	});
	const send = (key, opts = {}, paneOverrides = {}, scope = "emoji", input = { text: "", cursorPosition: 0 }) => {
		const ev = { key, modifiers: opts.mods || 0, isAutoRepeat: !!opts.held, accepted: false };
		const pane = makePane(paneOverrides);
		const action = LauncherKeys.handle(ev, pane, scope, input);
		return { ev, pane, action, input };
	};

	// Slash enters search when non-editable & searchable; auto-repeat suppresses side-effect.
	assert.equal(send(Qt.Key_Slash).ev.accepted, true);
	send(Qt.Key_Slash, { held: true });
	same(log.splice(0), ["search"]);

	// Plain vim J/K/H/L in non-editable grid mode; Ctrl+H/L moves cursor in editable mode.
	send(Qt.Key_J, {}, { grid: true });
	send(Qt.Key_L, {}, { grid: true });
	same(log.splice(0), [["step", 1, false], ["col", 1, false]]);
	const cur = send(Qt.Key_H, { mods: Qt.ControlModifier }, { editable: true }, "apps", { text: "abc", cursorPosition: 2 });
	assert.equal(cur.ev.accepted, true);
	assert.equal(cur.input.cursorPosition, 1);

	// Empty Backspace switches non-apps scope back to apps; Escape closes when pane.back() is false.
	assert.equal(send(Qt.Key_Backspace, {}, {}, "emoji", { text: "", cursorPosition: 0 }).action, "apps");
	assert.equal(send(Qt.Key_Backspace, {}, {}, "apps", { text: "", cursorPosition: 0 }).action, "");
	assert.equal(send(Qt.Key_Escape, {}, { back: () => true }).action, "");
	assert.equal(send(Qt.Key_Escape).action, "close");

	// Ctrl+R/E/P, Delete at end, Tab/Shift+Tab, and unaccepted Left clearing rowFocused.
	send(Qt.Key_R, { mods: Qt.ControlModifier });
	send(Qt.Key_E, { mods: Qt.ControlModifier });
	send(Qt.Key_P, { mods: Qt.ControlModifier });
	send(Qt.Key_Delete, {}, {}, "apps", { text: "ab", cursorPosition: 2 });
	send(Qt.Key_Tab, { mods: Qt.ShiftModifier });
	same(log.splice(0), ["reset", "edit", "copy", "remove", ["tab", -1, false]]);
	const nav = send(Qt.Key_Left, {}, { editable: true });
	assert.equal(nav.ev.accepted, false);
	assert.equal(nav.pane.rowFocused, false);
});

test("ListNav.step, wrap, and back handle boundaries and modifiers", () => {
	assert.equal(ListNav.step({ key: Qt.Key_J, modifiers: 0 }, 5, 0), 1);
	assert.equal(ListNav.step({ key: Qt.Key_Down, modifiers: 0 }, 5, 4), 4);
	assert.equal(ListNav.step({ key: Qt.Key_K, modifiers: 0 }, 5, 0), 0);
	assert.equal(ListNav.step({ key: Qt.Key_G, modifiers: 0 }, 5, 3), 0);
	assert.equal(ListNav.step({ key: Qt.Key_G, modifiers: Qt.ShiftModifier }, 5, 1), 4);
	assert.equal(ListNav.step({ key: 999, modifiers: 0 }, 5, 1), -1);

	assert.equal(ListNav.wrap(0, -1, 4, false), 3);
	assert.equal(ListNav.wrap(0, -1, 4, true), 0); // held key stops at top
	assert.equal(ListNav.wrap(3, 1, 4, false), 0);
	assert.equal(ListNav.wrap(3, 1, 4, true), 3); // held key stops at bottom
	assert.equal(ListNav.wrap(0, 1, 0, false), 0);

	assert.equal(ListNav.back({ key: Qt.Key_Escape }), true);
	assert.equal(ListNav.back({ key: Qt.Key_H }), true);
	assert.equal(ListNav.back({ key: Qt.Key_J }), false);
});

// --- Pointer (Input.js) ------------------------------------------------------
const Pointer = loadQmlJs("widgets/Input.js");

test("Pointer tracks movement threshold, hold window, and pick re-entry safety", () => {
	assert.equal(Pointer.moved(10, 10), false); // first sighting sets baseline
	assert.equal(Pointer.moved(10.2, 10.1), false); // sub-0.5px jitter ignored
	assert.equal(Pointer.moved(12, 10), true);

	Pointer.hold(5000);
	assert.equal(Pointer.moved(12, 10), false);
	assert.equal(Pointer.moved(50, 50), false); // held

	let seenPicking = false;
	Pointer.pick(() => {
		seenPicking = Pointer.picking;
	});
	assert.equal(seenPicking, true);
	assert.equal(Pointer.picking, false);

	// pick() resets flag even if callback throws
	assert.throws(() => {
		Pointer.pick(() => {
			throw new Error("boom");
		});
	});
	assert.equal(Pointer.picking, false);
});

// --- SettingsModel.js --------------------------------------------------------
const SettingsModel = loadQmlJs("SettingsModel.js");

test("SettingsModel quotes, formats, and round-trips flat, raw, and nested Lua tables", () => {
	assert.equal(SettingsModel.quote('a "b" \\c\nd'), '"a \\"b\\" \\\\c\\nd"');
	assert.equal(SettingsModel.unquote('"a \\"b\\" \\\\c\\nd"'), 'a "b" \\c\nd');
	assert.equal(SettingsModel.literal(true), "true");
	assert.equal(SettingsModel.literal(-1.5), "-1.5");
	assert.equal(SettingsModel.literal('hi "there"'), '"hi \\"there\\""');

	const raw = { "general:layout": '"dwindle"', "input:sensitivity": "-0.5", "misc:vrr": "1" };
	const rawLua = SettingsModel.formatTable("-- header\n", raw, true);
	same(SettingsModel.parseTable(rawLua, true), raw);

	const nested = {
		'desc:Monitor "A"': { mode: "2560x1440@144.00", scale: 1.25, vrr: 2, active: true },
		"eDP-1": { mode: "1920x1080@60.00", scale: 1, transform: 0 },
		[SettingsModel.layoutKey(["desc:Monitor B", "desc:Panel A"])]: {
			"desc:Panel A": "0x360",
			"desc:Monitor B": "1920x0",
		},
	};
	assert.equal(SettingsModel.layoutKey(["desc:B", "desc:A"]), "layout:desc:A|desc:B");
	assert.equal(SettingsModel.isLayoutKey("layout:desc:A|desc:B"), true);
	assert.equal(SettingsModel.isLayoutKey("desc:A"), false);
	const nestedLua = SettingsModel.formatTable("-- displays\n", nested, false);
	same(SettingsModel.parseTable(nestedLua, false), nested);
	// Tolerates missing trailing commas on the last field.
	same(SettingsModel.parseTable('return {\n\t["a"] = { x = 1, y = "ok" }\n}\n', false), { a: { x: 1, y: "ok" } });

	assert.equal(SettingsModel.luaTree("decoration:blur:passes", "3"), '{ ["decoration"] = { ["blur"] = { ["passes"] = 3 } } }');
	const mon = { name: "DP-1", description: "Monitor B", width: 2560, height: 1440, refreshRate: 60, x: 0, y: 0, scale: 1, transform: 0 };
	assert.equal(
		SettingsModel.monitorCall(mon, { "desc:Monitor B": { vrr: 2 } }, { scale: 1.25 }),
		'hl.monitor({ output = "desc:Monitor B", mode = "2560x1440@60.00", position = "0x0", scale = 1.25, transform = 0, vrr = 2 })'
	);
	assert.equal(
		SettingsModel.monitorCall(mon, {}, { disabled: true }),
		'require("hyprland.workspaces").disable("desc:Monitor B")'
	);
	assert.equal(SettingsModel.isActiveMonitor({ x: 0, disabled: false }), true);
	assert.equal(SettingsModel.isActiveMonitor({ x: 0, disabled: true }), false);
	assert.equal(SettingsModel.isActiveMonitor({ x: -20000, disabled: false }), false);
});

test("SettingsModel parses idle.conf, XKB layouts, and display 1/120 scales", () => {
	const idleText = SettingsModel.formatIdle({ lock: 300, dim: 180 });
	same(SettingsModel.parseIdle(idleText), { dim: 180, lock: 300 });

	const xkb = "! model\n  pc105  PC\n! layout\n  pl  Polish\n  us  English (US)\n! variant\n  foo  Bar\n";
	same(SettingsModel.parseXkbLayouts(xkb), [
		{ label: "English (US)", value: "us" },
		{ label: "Polish", value: "pl" },
	]);

	const resolutions = [
		{ width: 1920, height: 1080 },
		{ width: 2560, height: 1440 },
		{ width: 2560, height: 1600 },
		{ width: 3440, height: 1440 },
		{ width: 3840, height: 2160 },
	];
	const expectedPercents = [50, 75, 80, 100, 105, 110, 115, 120, 125, 133, 140, 150, 160, 167, 175, 180, 200, 250, 300];
	for (const mon of resolutions) {
		const list = SettingsModel.scales(mon);
		assert.equal(list[0], 0.5);
		assert.equal(list[list.length - 1], 3);
		// Strictly ascending, exact N/120 wp_fractional_scale_v1 steps, and unique rounded % labels.
		const seenPct = new Set();
		for (let i = 0; i < list.length; i++) {
			const s = list[i];
			if (i > 0)
				assert.ok(s > list[i - 1], `scales not strictly ascending at ${i}`);
			assert.ok(Math.abs(s * 120 - Math.round(s * 120)) < 1e-9, `scale ${s} is not on the 1/120 grid`);
			const pct = Math.round(s * 100);
			assert.ok(!seenPct.has(pct), `duplicate scale label ${pct}%`);
			seenPct.add(pct);
		}
		for (const pct of expectedPercents)
			assert.ok(seenPct.has(pct), `${mon.width}x${mon.height} missing ${pct}% scale`);
	}
	assert.equal(SettingsModel.displayName({ name: "eDP-1", make: "BOE", model: "X" }), "Built-in display");
	assert.equal(SettingsModel.displayName({ name: "DP-1", make: "LG", model: "UltraFine" }), "LG UltraFine");
	same(SettingsModel.monitorTabs([
		{ name: "eDP-1", make: "BOE", model: "X", disabled: false },
		{ name: "DP-1", make: "Dell", model: "U2723QE", disabled: false },
		{ name: "DP-2", make: "Dell", model: "U2723QE", disabled: true },
	]), [
		{ key: "eDP-1", label: "Built-in display", icon: "monitor" },
		{ key: "DP-1", label: "Dell U2723QE (DP-1)", icon: "monitor" },
		{ key: "DP-2", label: "Dell U2723QE (DP-2) (Off)", icon: "eye-off" },
	]);
});

test("SettingsModel formats, parses, clamps, steps, and describes settings entries", () => {
	const col = { kind: "color", source: "hyprland", section: "advanced", name: "general:col", value: "ff388bfd", defaultValue: "ee33ccff", desc: "Border" };
	assert.equal(SettingsModel.display(col), "rgba(388bfdff)");
	assert.equal(SettingsModel.inputText(col), "rgba(388bfdff)");
	assert.equal(SettingsModel.swatch(col), "#ff388bfd");
	assert.ok(SettingsModel.describe(col).includes("general:col"));
	assert.ok(SettingsModel.describe(col).includes("default rgba(33ccffee)"));

	const num = { kind: "float", min: 0, max: 1, step: 0.1, unit: "%", value: 0.5 };
	assert.equal(SettingsModel.display(num), "50%");
	assert.equal(SettingsModel.inputText(num), "50%");
	assert.equal(SettingsModel.range(num), " (0–100%)");
	assert.equal(SettingsModel.parse(num, "0,75"), 0.75);
	assert.equal(SettingsModel.parse(num, "75%"), 0.75);
	assert.equal(SettingsModel.parse(num, "75"), 0.75);
	assert.equal(SettingsModel.parse(num, "1.5"), undefined);
	assert.equal(SettingsModel.parse(num, "101%"), undefined);
	assert.equal(SettingsModel.stepped(num, 1), 0.6);
	assert.equal(SettingsModel.stepped({ kind: "float", min: 0, max: 1, step: 0.5, value: 0.8 }, 1), 1);
	assert.equal(SettingsModel.stepped({ kind: "bool", value: false }, 1), true);

	const scroll = { kind: "float", min: 0.2, max: 5, step: 0.1, unit: "×", value: 0.20000000298023224 };
	assert.equal(SettingsModel.inputText(scroll), "0.2");
	assert.equal(SettingsModel.parse(scroll, "1.5"), 1.5);
	assert.equal(SettingsModel.parse(scroll, "1.5×"), 1.5);
	assert.equal(SettingsModel.parse(scroll, "1.5x"), 1.5);
	assert.equal(SettingsModel.parse(scroll, "0.1"), undefined);

	const sens = { kind: "float", min: -1, max: 1, step: 0.05, value: 0 };
	assert.equal(SettingsModel.parse(sens, "-0.35"), -0.35);
	assert.equal(SettingsModel.parse(sens, "0.2"), 0.2);

	const boundedInt = { kind: "int", min: 1, max: 10, step: 1, value: 5 };
	assert.equal(SettingsModel.parse(boundedInt, "0.4"), undefined);

	const pct = { kind: "int", min: 0, max: 100, step: 3, unit: "%", value: 33 };
	assert.equal(SettingsModel.display(pct), "33%");
	assert.equal(SettingsModel.parse(pct, "50"), 50);
	assert.equal(SettingsModel.parse(pct, "50%"), 50);
	assert.equal(SettingsModel.parse(pct, "101"), undefined);
	assert.equal(SettingsModel.stepped(pct, 1), 36);
	assert.equal(SettingsModel.stepped({ ...pct, value: 1 }, -1), 0);

	// canStep identifies steppable settings (even at min/max endpoints) and excludes stepless/readOnly/text/color entries.
	const scaleChoices = [{ label: "50%", value: 0.5 }, { label: "100%", value: 1 }, { label: "300%", value: 3 }];
	assert.equal(SettingsModel.canStep({ kind: "enum", stepless: false, slider: true, value: 0.5, choices: scaleChoices }), true);
	assert.equal(SettingsModel.canStep({ kind: "enum", stepless: false, slider: true, value: 3, choices: scaleChoices }), true);
	assert.equal(SettingsModel.canStep({ kind: "enum", stepless: true, value: 1, choices: scaleChoices }), false);
	assert.equal(SettingsModel.canStep({ kind: "enum", value: 1, choices: [{ label: "100%", value: 1 }] }), false);
	assert.equal(SettingsModel.canStep({ kind: "enum", value: 1, choices: [] }), false);
	assert.equal(SettingsModel.canStep({ ...pct, value: 0 }), true);
	assert.equal(SettingsModel.canStep({ ...pct, value: 100 }), true);
	assert.equal(SettingsModel.canStep({ kind: "bool", value: false }), true);
	assert.equal(SettingsModel.canStep({ kind: "bool", stepless: true, value: true }), false);
	assert.equal(SettingsModel.canStep({ kind: "int", readOnly: true, min: 0, max: 10, step: 1, value: 5 }), false);
	assert.equal(SettingsModel.canStep({ kind: "text", value: "foo" }), false);
	assert.equal(SettingsModel.canStep({ kind: "color", value: "#388bfd" }), false);
	assert.equal(SettingsModel.canStep({ kind: "arrange", value: "eDP-1" }), false);
	assert.equal(SettingsModel.canStep({ kind: "shortcut", stepless: true, value: "B" }), false);
	assert.equal(SettingsModel.canStep(null), false);

	// hasSlider distinguishes inline slider controls (bounded numbers + slider enums) from plain text/enum/unbounded inputs.
	assert.equal(SettingsModel.hasSlider({ kind: "int", min: 0, max: 24, step: 1, value: 12 }), true);
	assert.equal(SettingsModel.hasSlider({ kind: "enum", slider: true, value: 1, choices: scaleChoices }), true);
	assert.equal(SettingsModel.hasSlider({ kind: "int", min: null, max: null, step: 1, value: 5 }), false);
	assert.equal(SettingsModel.hasSlider({ kind: "int", readOnly: true, min: 0, max: 10, value: 5 }), false);

	// Enum sliders format, describe range, and parse consistently with numeric sliders.
	const cursorSlider = {
		kind: "enum", slider: true, value: 24,
		choices: [{ label: "16 px", value: 16 }, { label: "24 px", value: 24 }, { label: "32 px", value: 32 }, { label: "64 px", value: 64 }],
	};
	assert.equal(SettingsModel.inputText(cursorSlider), "24 px");
	assert.equal(SettingsModel.range(cursorSlider), " (16 px–64 px)");
	assert.equal(SettingsModel.parse(cursorSlider, "32 px"), 32);
	assert.equal(SettingsModel.parse(cursorSlider, "30"), 32);
	assert.equal(SettingsModel.parse(cursorSlider, "10"), undefined);
	assert.equal(SettingsModel.parse(cursorSlider, "abc"), undefined);
	const customScale = { kind: "enum", slider: true, value: 1, choices: scaleChoices, custom: t => t === "125%" ? 1.25 : undefined };
	assert.equal(SettingsModel.inputText(customScale), "100%");
	assert.equal(SettingsModel.range(customScale), " (50%–300%)");
	assert.equal(SettingsModel.parse(customScale, "125%"), 1.25);
});

test("SettingsModel handles 2D monitor arrangement overlap, touching, gaps, stops, magnetic snapping, and normalization", () => {
	const a = { output: "eDP-1", x: 0, y: 0, w: 1920, h: 1080 };
	const b = { output: "DP-1", x: 1920, y: 0, w: 2560, h: 1440 };
	const gap = { output: "DP-1", x: 2000, y: 0, w: 2560, h: 1440 };
	assert.equal(SettingsModel.overlaps(a, b), false);
	assert.equal(SettingsModel.touching(a, b), true);
	assert.equal(SettingsModel.apart([a, b]), false);
	assert.equal(SettingsModel.apart([a, gap]), true);
	assert.equal(SettingsModel.layoutValid([a, b]), true);
	assert.equal(SettingsModel.layoutValid([a, gap]), false);
	assert.equal(SettingsModel.layoutValid([a, { output: "DP-1", x: 100, y: 0, w: 1920, h: 1080 }]), false);

	// 4 monitors forming 2 disconnected pairs must still report apart = true.
	const p1 = { output: "M1", x: 0, y: 0, w: 1920, h: 1080 };
	const p2 = { output: "M2", x: 1920, y: 0, w: 1920, h: 1080 };
	const p3 = { output: "M3", x: 5000, y: 0, w: 1920, h: 1080 };
	const p4 = { output: "M4", x: 6920, y: 0, w: 1920, h: 1080 };
	assert.equal(SettingsModel.apart([p1, p2, p3, p4]), true);

	// canPlace rejects both overlaps and gaps.
	assert.equal(SettingsModel.canPlace([a, b], 0, 0, 360), true);
	assert.equal(SettingsModel.canPlace([a, b], 0, 100, 0), false);
	assert.equal(SettingsModel.canPlace([a, b], 0, -200, 0), false);

	// moveStop slides along shared edges and jumps cleanly to adjacent edges across axes (never leaves a gap).
	same(SettingsModel.moveStop([a, b], 0, 0, 1), { x: 0, y: 360 });
	const left = { output: "DP-6", x: 0, y: 0, w: 1920, h: 1080 };
	const right = { output: "DP-5", x: 1920, y: 0, w: 1920, h: 1080 };
	same(SettingsModel.moveStop([left, right], 1, 0, 1), { x: 0, y: 1080 });
	same(SettingsModel.moveStop([left, right], 1, 0, -1), { x: 0, y: -1080 });

	// snapped pulls both overlapping and gapped drops flush to the nearest valid neighbor edge.
	same(SettingsModel.snapped([a, b], 0, 10, 5, 15), { x: 0, y: 0 });
	same(SettingsModel.snapped([a, b], 0, 30, 5, 15), { x: 0, y: 0 });
	same(SettingsModel.snapped([a, b], 0, -300, 100, 15), { x: 0, y: 100 });
	same(SettingsModel.normalizePlaces([{ output: "eDP-1", x: -1920, y: 360 }, { output: "DP-1", x: 0, y: 0 }]), {
		"eDP-1": "0x360",
		"DP-1": "1920x0",
	});

	// commitDrag moves a bridge monitor across a peer, re-attaches disconnected peers, and normalizes to (0, 0).
	const tri = [
		{ output: "L", x: 0, y: 0, w: 1920, h: 1080 },
		{ output: "M", x: 1920, y: 0, w: 1920, h: 1080 },
		{ output: "R", x: 3840, y: 0, w: 1920, h: 1080 },
	];
	const dragged = SettingsModel.snapped(tri, 1, 5760, 0, 15);
	same(dragged, { x: 5760, y: 0 });
	const committed = SettingsModel.commitDrag(tri, 1, dragged.x, dragged.y);
	assert.ok(committed !== null && SettingsModel.layoutValid(committed));
	assert.equal(Math.min(...committed.map(d => d.x)), 0);
	assert.equal(Math.min(...committed.map(d => d.y)), 0);

	// snapScale, logicalSize, reflowLayout, and applyPlaces keep scaled multi-monitor layouts flush.
	assert.equal(SettingsModel.snapScale(1.33), 160 / 120);
	assert.equal(SettingsModel.snapScale(0), 1);
	same(SettingsModel.logicalSize({ width: 2560, height: 1440, scale: 1.33, transform: 0 }), { w: 1920, h: 1080 });
	same(SettingsModel.logicalSize({ width: 1920, height: 1080, scale: 1, transform: 0 }, { transform: 1 }), { w: 1080, h: 1920 });
	const mons = [
		{ name: "DP-8", description: "Desk L", x: 0, y: 0, width: 1920, height: 1080, scale: 1, transform: 0 },
		{ name: "DP-7", description: "Desk R", x: 1920, y: 0, width: 1920, height: 1080, scale: 1, transform: 0 },
	];
	const reflowed = SettingsModel.reflowLayout(mons, "desc:Desk L", { scale: 0.9 });
	same(reflowed, { "desc:Desk L": "0x0", "desc:Desk R": "2133x0" });
	const applied = SettingsModel.applyPlaces({ "desc:Desk L": { scale: 0.9, position: "0x0" } }, reflowed);
	assert.equal(applied["desc:Desk L"].position, undefined);
	same(applied["layout:desc:Desk L|desc:Desk R"], { "desc:Desk L": "0x0", "desc:Desk R": "2133x0" });

	// 3-monitor L-layout (A above B, C right of A): widening B keeps C flush against A with valid layout.
	const lMons = [
		{ name: "DP-1", description: "Top L", x: 0, y: 0, width: 1920, height: 1080, scale: 1, transform: 0 },
		{ name: "eDP-1", description: "Bot L", x: 0, y: 1080, width: 1920, height: 1080, scale: 1, transform: 0 },
		{ name: "DP-2", description: "Top R", x: 1920, y: 0, width: 1920, height: 1080, scale: 1, transform: 0 },
	];
	const lPlaces = SettingsModel.reflowLayout(lMons, "desc:Bot L", { scale: 0.9 });
	same(lPlaces, { "desc:Top L": "0x0", "desc:Bot L": "0x1080", "desc:Top R": "1920x0" });
});

// --- CommandQueue.js ---------------------------------------------------------
const CommandQueue = loadQmlJs("widgets/CommandQueue.js");

test("CommandQueue FIFO mode runs requests in order and clears busy when drained", () => {
	const st = CommandQueue.create("queue");
	assert.equal(CommandQueue.isBusy(st), false);

	const r1 = CommandQueue.submit(st, { argv: ["echo", "1"], stdin: "in1", done: () => "d1" });
	assert.equal(r1.action, "start");
	assert.equal(r1.entry.stdin, "in1");
	assert.equal(CommandQueue.isBusy(st), true);

	const r2 = CommandQueue.submit(st, { argv: ["echo", "2"], done: () => "d2" });
	assert.equal(r2.action, "queued");
	const r3 = CommandQueue.submit(st, { argv: ["echo", "3"] });
	assert.equal(r3.action, "queued");

	const f1 = CommandQueue.finish(st, r1.entry.gen, 0);
	assert.equal(f1.action, "start");
	assert.equal(f1.stale, false);
	assert.equal(f1.settled, false);
	assert.equal(f1.done(), "d1");
	same(f1.entry.argv, ["echo", "2"]);
	assert.equal(CommandQueue.isBusy(st), true);

	const f2 = CommandQueue.finish(st, f1.entry.gen, 0);
	assert.equal(f2.action, "start");
	assert.equal(f2.done(), "d2");
	same(f2.entry.argv, ["echo", "3"]);

	const f3 = CommandQueue.finish(st, f2.entry.gen, 0);
	assert.equal(f3.action, "idle");
	assert.equal(f3.settled, true);
	assert.equal(f3.settledCode, 0);
	assert.equal(CommandQueue.isBusy(st), false);
});

test("CommandQueue latest mode coalesces per key, supports '*', and preserves batch errors", () => {
	const st = CommandQueue.create("latest");
	const r1 = CommandQueue.submit(st, { argv: ["apply-ui", "--set=a=1"], key: "a" });
	assert.equal(r1.action, "start");

	// Distinct keys both stay queued; duplicate key keeps only the newest value.
	CommandQueue.submit(st, { argv: ["apply-ui", "--set=a=2"], key: "a" });
	CommandQueue.submit(st, { argv: ["apply-ui", "--set=b=1"], key: "b" });
	CommandQueue.submit(st, { argv: ["apply-ui", "--set=a=3"], key: "a" });

	// Earlier failure (code 2) must not be masked when later queued runs exit 0.
	const f1 = CommandQueue.finish(st, r1.entry.gen, 2);
	assert.equal(f1.action, "start");
	same(f1.entry.argv, ["apply-ui", "--set=b=1"]);

	// Wildcard "*" clears pending distinct keys.
	CommandQueue.submit(st, { argv: ["apply-ui", "--reset-all"], key: "*" });
	const f2 = CommandQueue.finish(st, f1.entry.gen, 0);
	assert.equal(f2.action, "start");
	same(f2.entry.argv, ["apply-ui", "--reset-all"]);

	const f3 = CommandQueue.finish(st, f2.entry.gen, 0);
	assert.equal(f3.action, "idle");
	assert.equal(f3.settled, true);
	assert.equal(f3.settledCode, 2);

	// Next fresh batch resets batchError back to 0.
	const rNext = CommandQueue.submit(st, { argv: ["apply-ui", "--set=c=1"], key: "c" });
	const fNext = CommandQueue.finish(st, rNext.entry.gen, 0);
	assert.equal(fNext.settledCode, 0);
});

test("CommandQueue replace mode and cancel suppress stale exits and start replacement", () => {
	const st = CommandQueue.create("replace");
	assert.equal(CommandQueue.cancel(st).action, "noop");

	const r1 = CommandQueue.submit(st, { argv: ["fd", "a"], done: () => "stale" });
	const r2 = CommandQueue.submit(st, { argv: ["fd", "ab"], done: () => "fresh" });
	assert.equal(r2.action, "kill");
	assert.equal(CommandQueue.isBusy(st), true);

	// Dying process exit is marked stale (done skipped), and immediately launches replacement.
	const f1 = CommandQueue.finish(st, r1.entry.gen, 15);
	assert.equal(f1.stale, true);
	assert.equal(f1.done, null);
	assert.equal(f1.action, "start");
	same(f1.entry.argv, ["fd", "ab"]);

	// Replacement completes normally without inheriting the killed run's exit code.
	const f2 = CommandQueue.finish(st, f1.entry.gen, 0);
	assert.equal(f2.stale, false);
	assert.equal(f2.done(), "fresh");
	assert.equal(f2.settled, true);
	assert.equal(f2.settledCode, 0);

	// Explicit cancel invalidates active run and suppresses settled on exit.
	const r3 = CommandQueue.submit(st, { argv: ["wifi", "join"], stdin: "secret\n" });
	assert.equal(CommandQueue.cancel(st).action, "kill");
	assert.equal(CommandQueue.isBusy(st), false);
	const f3 = CommandQueue.finish(st, r3.entry.gen, 15);
	assert.equal(f3.stale, true);
	assert.equal(f3.settled, false);
	assert.equal(f3.action, "idle");
});

// --- AudioModel.js -----------------------------------------------------------
const AudioModel = loadQmlJs("AudioModel.js");

const mkStream = (id, name, props = {}, extra = {}) => ({
	id,
	name,
	audio: {},
	isStream: true,
	isSink: true,
	ready: true,
	properties: props,
	...extra,
});

test("AudioModel.supportsStereoPeak rejects mono, unready, and empty-channel nodes", () => {
	const FL = 3, FR = 4, MONO = 2;
	assert.equal(AudioModel.supportsStereoPeak(null, FL, FR), false);
	assert.equal(AudioModel.supportsStereoPeak({ ready: false, audio: { channels: [FL, FR] } }, FL, FR), false);
	assert.equal(AudioModel.supportsStereoPeak({ ready: true, audio: { channels: [MONO] } }, FL, FR), false);
	assert.equal(AudioModel.supportsStereoPeak({ ready: true, audio: { channels: [] } }, FL, FR), false);
	assert.equal(AudioModel.supportsStereoPeak({ ready: true, audio: { channels: [FL] } }, FL, FR), false);
	assert.equal(AudioModel.supportsStereoPeak({ ready: true, audio: { channels: [FL, FR] } }, FL, FR), true);
	assert.equal(AudioModel.supportsStereoPeak({ ready: true, audio: { channels: [FL, FR, 5, 6] } }, FL, FR), true);
});

test("AudioModel hard-ignores non-playback nodes, system/event roles, and loopback/UI utilities", () => {
	assert.equal(AudioModel.isHardIgnored(null), true);
	assert.equal(AudioModel.isHardIgnored({ id: 1, name: "sink", audio: {}, isStream: false, isSink: true }), true);
	assert.equal(AudioModel.isHardIgnored({ id: 2, name: "mic", audio: {}, isStream: true, isSink: false }), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(3, "bell", { "media.role": "Notification" })), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(4, "ping", { "media.role": "event" })), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(5, "warn", { "media.role": "alert" })), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(6, "spk", { "media.role": "test" })), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(61, "acc", { "media.role": "accessibility" })), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(62, "app-chime", { "media.name": "Notification sound" })), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(63, "app-bell", { "media.name": "Bell" })), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(64, "generic-stream", { "media.role": "stream" })), false);
	assert.equal(AudioModel.hasIntrinsicMediaRole(mkStream(64, "generic-stream", { "media.role": "stream" })), false);
	assert.equal(AudioModel.isHardIgnored(mkStream(7, "pw-play", { "application.name": "pw-play" })), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(8, "quickshell-peak", { "application.process.binary": "quickshell" })), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(9, "obs-loopback", {})), true);
	assert.equal(AudioModel.isHardIgnored(mkStream(10, "AppA", { "application.name": "AppA", "application.process.binary": "appa" })), false);
});

test("AudioModel.isTrackablePlaybackStream uses only immutable registry fields (never reads bound properties)", () => {
	const guarded = { id: 109, name: "terminal-bell", audio: {}, isStream: true, isSink: true };
	Object.defineProperty(guarded, "properties", {
		get() {
			throw new Error("isTrackablePlaybackStream must not read bound node.properties");
		},
	});
	assert.equal(AudioModel.isTrackablePlaybackStream(guarded), true);
	assert.equal(AudioModel.isTrackablePlaybackStream(null), false);
	assert.equal(AudioModel.isTrackablePlaybackStream({ id: 1, name: "sink", audio: {}, isStream: false, isSink: true }), false);
	assert.equal(AudioModel.isTrackablePlaybackStream({ id: 2, name: "mic", audio: {}, isStream: true, isSink: false }), false);
	assert.equal(AudioModel.isTrackablePlaybackStream(mkStream(7, "pw-play", {})), false);
	assert.equal(AudioModel.isTrackablePlaybackStream(mkStream(8, "quickshell-peak", {})), false);
	assert.equal(AudioModel.isTrackablePlaybackStream(mkStream(9, "obs-loopback", {})), false);
	// A bell/notification stream whose node.name is generic remains trackable even after bound
	// properties classify it as hard-ignored, avoiding bind/unbind oscillation.
	const bellBound = mkStream(109, "terminal", { "media.role": "event", "media.name": "Bell" });
	assert.equal(AudioModel.isTrackablePlaybackStream(bellBound), true);
	assert.equal(AudioModel.isHardIgnored(bellBound), true);
});

test("AudioModel rejects unlabeled transient app chimes while admitting media roles, MPRIS, calls, and qualified streams", () => {
	const appChime = mkStream(69, "AppA", {
		"application.name": "AppA",
		"application.process.binary": "appa",
		"application.process.id": "1001",
		"media.name": "Playback",
	});
	const unready = mkStream(70, "AppA", {}, { ready: false });
	const player = mkStream(81, "music", { "application.name": "MusicPlayer", "media.role": "Music" });
	const browser = mkStream(134, "BrowserA", { "application.name": "BrowserA", "application.process.binary": "browsera", "media.name": "Playback" });
	const call = mkStream(200, "VoiceApp", { "application.name": "VoiceApp", "application.process.binary": "voiceapp", "application.process.id": "1002" });
	const game = mkStream(201, "GameA", { "application.name": "GameA", "application.process.binary": "gamea" });
	const emptyMic = AudioModel.collectMicKeys([]);

	// Unready nodes and unlabeled Electron/app notification chimes are never admitted without qualification.
	assert.equal(AudioModel.isQualifiedStream(unready, false, emptyMic, {}), false);
	assert.equal(AudioModel.isQualifiedStream(appChime, false, emptyMic, {}), false);

	// Explicit media roles and active MPRIS players qualify immediately even when paused/corked.
	assert.equal(AudioModel.isQualifiedStream(player, false, emptyMic, {}), true);
	assert.equal(AudioModel.isQualifiedStream(browser, true, emptyMic, {}), true);
	assert.equal(AudioModel.isQualifiedStream(browser, false, emptyMic, {}), false);

	// Apps actively capturing the microphone (voice calls) qualify immediately by PID or binary.
	const micGroups = [
		{ target: { isStream: true, name: "pw-record", properties: { "application.process.binary": "pw-record" } } },
		{ target: { isStream: true, name: "echo_cancel_capture", properties: {} } },
		{ target: { isStream: true, name: "effect_input.rnnoise", properties: {} } },
		{ target: { isStream: true, name: "VoiceApp input", properties: { "application.process.id": "1002", "application.process.binary": "voiceapp" } } },
	];
	const micNodes = AudioModel.micCaptureNodes(micGroups);
	assert.equal(micNodes.length, 1);
	const micKeys = AudioModel.collectMicKeys(micNodes);
	assert.equal(AudioModel.isQualifiedStream(call, false, micKeys, {}), true);
	assert.equal(AudioModel.isQualifiedStream(appChime, false, micKeys, {}), false);

	// Unlabeled non-MPRIS streams (e.g. games/mpv) enter once they prove sustained audible output.
	assert.equal(AudioModel.isQualifiedStream(game, false, emptyMic, {}), false);
	assert.equal(AudioModel.isQualifiedStream(game, false, emptyMic, { 201: true }), true);
});

test("AudioModel filters real output sink links and prunes departed qualified IDs", () => {
	const ids = { 81: true, 201: true };
	const realSink = { id: 74, name: "alsa_output.usb", isSink: true, isStream: false };
	const recordMix = { id: 90, name: "record_mix", isSink: true, isStream: false };
	const peakMon = { id: 91, name: "quickshell", isSink: false, isStream: true };

	assert.equal(AudioModel.isRealSinkLink({ source: { id: 81 }, target: realSink }, ids), true);
	assert.equal(AudioModel.isRealSinkLink({ source: { id: 81 }, target: recordMix }, ids), false);
	assert.equal(AudioModel.isRealSinkLink({ source: { id: 81 }, target: peakMon }, ids), false);
	assert.equal(AudioModel.isRealSinkLink({ source: { id: 999 }, target: realSink }, ids), false);

	assert.equal(AudioModel.pruneQualifiedIds({ 201: true }, [{ id: 201 }]), null);
	same(AudioModel.pruneQualifiedIds({ 201: true, 202: true }, [{ id: 201 }]), { 201: true });
	same(AudioModel.pruneQualifiedIds({ 202: true }, []), {});
});

const mkPlayer = (dbusName, identity, desktopEntry, isPlaying, canPause = true) => ({
	dbusName,
	identity,
	desktopEntry,
	isPlaying,
	canPause,
});

const mkPlayers = {
	spotify: (playing = true) => mkPlayer("org.mpris.MediaPlayer2.spotify", "Spotify", "spotify", playing),
	browser: (playing = true, inst = 1234) => mkPlayer(`org.mpris.MediaPlayer2.chromium.instance${inst}`, "Ardia", "ardia", playing),
	firefox: (playing = true, name = "Mozilla Firefox") => mkPlayer("org.mpris.MediaPlayer2.firefox.instance42", name, "firefox", playing),
	vlc: (playing = true) => mkPlayer("org.mpris.MediaPlayer2.vlc", "VLC media player", "vlc", playing),
	radio: () => mkPlayer("org.mpris.MediaPlayer2.radio", "Radio", "radio", true, false),
	playerctld: () => mkPlayer("org.mpris.MediaPlayer2.playerctld", "playerctld", "playerctld", true),
};
const makePlaybackHarness = () => {
	let st = AudioModel.createSingletonState();
	return (players, streams, now, seedOnly = false, locked = false) => {
		const r = AudioModel.reconcileSingletonPlayback(st, players, streams, now, seedOnly, locked);
		st = r.nextState;
		return r.toPause.map((p) => p.dbusName);
	};
};

test("AudioModel singleton playback seeds startup without pausing and pauses previous MPRIS player when newcomer starts", () => {
	const { spotify, browser, vlc, radio } = mkPlayers;
	const step = makePlaybackHarness();

	// Startup seed: already-playing players (even multiple) are recorded without pausing.
	same(step([spotify(true), browser(true)], [], 1000, true), []);
	// Once startup settle finishes, still no pause if nothing new started.
	same(step([spotify(true), browser(true)], [], 2000), []);
	// Browser stops; Spotify keeps playing.
	same(step([spotify(true), browser(false)], [], 2500), []);
	// Video starts in browser while Spotify plays -> pause Spotify, keep browser playing.
	same(step([browser(true), spotify(true)], [], 3000), ["org.mpris.MediaPlayer2.spotify"]);
	// Reverse direction: after Spotify settles and user resumes it, browser pauses.
	same(step([browser(true), spotify(false)], [], 3300), []);
	same(step([spotify(true), browser(true)], [], 5000), ["org.mpris.MediaPlayer2.chromium.instance1234"]);

	// Unpausable player is skipped cleanly when a third player starts.
	const stepUnpausable = makePlaybackHarness();
	stepUnpausable([radio()], [], 6000);
	same(stepUnpausable([vlc(true), radio()], [], 7000), []);
});

test("AudioModel singleton playback avoids duplicate pauses on slow players and handles rapid toggling", () => {
	const { spotify, firefox, vlc } = mkPlayers;
	const step = makePlaybackHarness();
	step([spotify(true)], [], 1000);

	// Firefox starts -> pauses Spotify.
	same(step([firefox(true), spotify(true)], [], 2000), ["org.mpris.MediaPlayer2.spotify"]);
	// Rapid state burst before Spotify reports isPlaying=false -> no duplicate pause, Firefox untouched.
	same(step([firefox(true), spotify(true)], [], 2100), []);
	// Once Spotify stops, rapid A -> B -> A toggling within < 1000ms clears cooldown on stop and
	// pauses the other player instead of leaving both playing.
	same(step([firefox(true), spotify(false)], [], 2200), []);
	same(step([spotify(true), firefox(true)], [], 2400), ["org.mpris.MediaPlayer2.firefox.instance42"]);
	same(step([spotify(true), firefox(false)], [], 2500), []);
	same(step([firefox(true), spotify(true)], [], 2700), ["org.mpris.MediaPlayer2.spotify"]);
	// Third player starting while Spotify is still pausing only pauses Firefox (no duplicate pause to Spotify).
	same(step([vlc(true), firefox(true), spotify(true)], [], 2800), ["org.mpris.MediaPlayer2.firefox.instance42"]);
});

test("AudioModel singleton playback pauses MPRIS for non-MPRIS qualified streams without self-pausing or pausing on notifications", () => {
	const spotify = mkPlayers.spotify(true);
	const browser = mkPlayers.browser(false, 777);
	const speech = mkPlayer("org.mpris.MediaPlayer2.speech-dispatcher", "speech-dispatcher", "speech-dispatcher", true);
	const playerctld = mkPlayers.playerctld();

	assert.equal(AudioModel.isIgnoredMprisPlayer(speech), true);
	assert.equal(AudioModel.isIgnoredMprisPlayer(playerctld), true);
	assert.equal(AudioModel.isIgnoredMprisPlayer(spotify), false);

	const spotifyStream = mkStream(10, "spotify", { "application.name": "Spotify", "application.process.binary": "spotify", "media.role": "Music" });
	const browserStream = mkStream(11, "Ardia", { "application.name": "Ardia", "application.process.binary": "ardia", "application.process.id": "777" });
	const notifyStream = mkStream(12, "bell", { "application.name": "Notify", "media.role": "notification" });
	const chimeStream = mkStream(13, "pw-play", { "application.name": "pw-play" });
	const mpvStream = mkStream(14, "mpv", { "application.name": "mpv", "application.process.binary": "mpv", "media.role": "video" });

	assert.equal(AudioModel.findMprisForStream(spotifyStream, [spotify, browser]), spotify);
	assert.equal(AudioModel.findMprisForStream(browserStream, [spotify, browser]), browser);
	assert.equal(AudioModel.findMprisForStream(mpvStream, [spotify, browser]), null);

	// Seed with Spotify playing (and ignored system MPRIS entries present).
	const step = makePlaybackHarness();
	step([spotify, browser, speech, playerctld], [], 1000);
	// Spotify's own PipeWire stream, a paused browser's lingering stream, and notification/system chimes
	// must NOT pause Spotify.
	same(step([spotify, browser, speech, playerctld], [spotifyStream, browserStream, notifyStream, chimeStream], 2000), []);
	// A qualified non-MPRIS video/game stream (mpv without MPRIS) starts -> pauses Spotify.
	same(step([spotify, browser], [spotifyStream, mpvStream], 3000), ["org.mpris.MediaPlayer2.spotify"]);
	// Steady-state re-evaluation while mpv keeps playing does not re-trigger pause.
	same(step([spotify, browser], [mpvStream], 4500), []);
});

test("AudioModel blocks playback-starting media actions while locked and pauses all playing players on lock", () => {
	// Action gating: unlocked allows all valid actions; locked permits only pause and rejects unknowns.
	for (const act of ["play", "toggle", "play-pause", "next", "prev", "previous", "seek"]) {
		assert.equal(AudioModel.canRunMediaAction(act, false), true, `${act} unlocked`);
		assert.equal(AudioModel.canRunMediaAction(act, true), false, `${act} locked`);
	}
	assert.equal(AudioModel.canRunMediaAction("pause", false), true);
	assert.equal(AudioModel.canRunMediaAction("pause", true), true);
	assert.equal(AudioModel.canRunMediaAction("bogus", false), false);
	assert.equal(AudioModel.canRunMediaAction("bogus", true), false);
	assert.equal(AudioModel.normalizeMediaAction("Toggle"), "play-pause");
	assert.equal(AudioModel.normalizeMediaAction("prev"), "previous");

	const { spotify, radio, playerctld } = mkPlayers;
	const firefox = (playing) => mkPlayers.firefox(playing, "Firefox");
	const mpvStream = mkStream(14, "mpv", { "application.name": "mpv", "application.process.binary": "mpv", "media.role": "video" });

	// Locking when already paused is a strict no-op (never emits anything to toggle).
	same(makePlaybackHarness()([spotify(false), firefox(false)], [], 1000, false, true), []);

	// Locking with multiple MPRIS players playing pauses ALL pausable real players, even during startup seedOnly,
	// while skipping unpausable and ignored players and tolerating non-MPRIS streams.
	const step = makePlaybackHarness();
	same(
		step([spotify(true), firefox(true), radio(), playerctld()], [mpvStream], 2000, true, true),
		["org.mpris.MediaPlayer2.spotify", "org.mpris.MediaPlayer2.firefox.instance42"]
	);
	// Burst while slow players have not yet reported stopped does not spam duplicate pauses.
	same(step([spotify(true), firefox(true)], [mpvStream], 2100, false, true), []);
	// Once stopped, an external attempt to start playback while still locked is paused immediately.
	same(step([spotify(false), firefox(false)], [], 2200, false, true), []);
	same(step([spotify(true), firefox(false)], [], 2300, false, true), ["org.mpris.MediaPlayer2.spotify"]);
	// Rapid unlock -> play -> re-lock -> unlock cycle leaves normal singleton playback working cleanly.
	same(step([spotify(false), firefox(false)], [], 2400, false, false), []);
	same(step([spotify(true), firefox(false)], [], 2500, false, false), []);
	same(step([spotify(true), firefox(false)], [], 2550, false, true), ["org.mpris.MediaPlayer2.spotify"]);
	same(step([spotify(false), firefox(false)], [], 2600, false, false), []);
	same(step([spotify(true), firefox(true)], [], 2700, false, false), ["org.mpris.MediaPlayer2.firefox.instance42"]);
});

test("AudioModel playback-start OSD triggers on external play without startup, lock, echo, or metadata spam", () => {
	const mkTitled = (base, title) => ({ ...base, trackTitle: title });
	let st = AudioModel.createPlaybackOsdState();
	const step = (players, now, seedOnly = false, locked = false) => {
		const r = AudioModel.detectPlaybackOsdStart(st, players, now, seedOnly, locked);
		st = r.nextState;
		return r.player ? r.player.dbusName : null;
	};

	const sp = (playing, title = "Song A") => mkTitled(mkPlayers.spotify(playing), title);
	const br = (playing, title = "Video 1") => mkTitled(mkPlayers.browser(playing), title);

	// Startup/reload seed: already-playing players and ignored utilities do not trigger OSD.
	assert.equal(step([sp(true), mkPlayers.playerctld()], 1000, true), null);
	assert.equal(step([sp(true), mkPlayers.playerctld()], 2000), null);

	// Rapid track metadata updates while already playing do not spam OSD.
	assert.equal(step([sp(true, "Song B")], 2200), null);
	assert.equal(step([sp(true, "Song C")], 2400), null);

	// Brief seek/buffer micro-pause (<500ms) on same track is suppressed; changed track triggers.
	assert.equal(step([sp(false, "Song C")], 3000), null);
	assert.equal(step([sp(true, "Song C")], 3300), null);
	assert.equal(step([sp(false, "Song C")], 4000), null);
	assert.equal(step([sp(true, "Song D")], 4250), "org.mpris.MediaPlayer2.spotify");

	// Real pause -> resume (>500ms) and newly appearing playing player both trigger OSD.
	assert.equal(step([sp(false, "Song D")], 5000), null);
	assert.equal(step([sp(true, "Song D")], 5700), "org.mpris.MediaPlayer2.spotify");
	assert.equal(step([br(true, "Video 1"), sp(true, "Song D")], 6200), "org.mpris.MediaPlayer2.chromium.instance1234");

	// Hardware key / manual mediaControl suppresses the matching D-Bus Playing echo.
	assert.equal(step([br(false, "Video 1"), sp(false, "Song D")], 7000), null);
	st = AudioModel.noteManualMediaControl(st, "org.mpris.MediaPlayer2.spotify", 7800);
	assert.equal(step([sp(true, "Song D"), br(false, "Video 1")], 7900), null);
	// Different player starting externally is still detected while another has manual suppression.
	assert.equal(step([sp(true, "Song D"), br(true, "Video 2")], 8000), "org.mpris.MediaPlayer2.chromium.instance1234");

	// Lock screen suppresses playback-start OSD.
	assert.equal(step([sp(false), br(false)], 9000, false, true), null);
	assert.equal(step([sp(true), br(false)], 9600, false, true), null);
});

test("AudioModel.visibleDevices hides raw mic wrapped behind echo-cancel while preserving external mics and fallback safety", () => {
	const mkDev = (id, name, description, isSink = false) => ({
		id,
		name,
		description,
		audio: {},
		isStream: false,
		isSink,
	});
	const ecSource = mkDev(41, "echo_cancel_source", "Built-in Mic (Noise Canceled)");
	const rawMic = mkDev(69, "alsa_input.pci-0000_00_1f.3.analog-stereo", "Built-in Audio Analog Stereo");
	const usbMic = mkDev(70, "alsa_input.usb-headset.mono-fallback", "USB Headset Mic");
	const unpluggedMic = mkDev(71, "alsa_input.dock.mono-fallback", "Dock Mic");
	const recordMix = mkDev(90, "record_mix", "record_mix");
	const ecCapture = { id: 40, name: "echo_cancel_capture", audio: {}, isStream: true, isSink: false };
	const ecSinkMon = { id: 42, name: "echo-cancel-sink", audio: {}, isStream: true, isSink: false };

	// Guard: device filtering must never touch bound node.properties.
	Object.defineProperty(rawMic, "properties", {
		get() {
			throw new Error("visibleDevices must not read bound node.properties");
		},
	});

	const meta = {
		[rawMic.name]: { icon: "mic", available: true, wrappedBy: ecSource.name },
		[ecSource.name]: { icon: "mic", available: true },
		[usbMic.name]: { icon: "headphones", available: true },
		[unpluggedMic.name]: { icon: "mic", available: false },
	};

	// Hides raw mic (and unplugged dock mic / record_mix) while keeping noise-canceled + USB mic.
	const normal = AudioModel.visibleDevices([ecSource, rawMic, usbMic, unpluggedMic, recordMix], [], meta, false, ecSource.id);
	same(
		normal.map((d) => ({ value: d.value, icon: d.icon })),
		[
			{ value: ecSource.id, icon: "mic" },
			{ value: usbMic.id, icon: "headphones" },
		]
	);

	// Even if raw mic is temporarily default, keep it hidden while echo_cancel_source is present (never empty).
	const rawDefault = AudioModel.visibleDevices([ecSource, rawMic], [], meta, false, rawMic.id);
	same(rawDefault.map((d) => d.value), [ecSource.id]);

	// Direct PipeWire graph fallback works with empty deviceMeta and ignores echo-cancel-sink links.
	const links = [
		{ source: rawMic, target: ecCapture },
		{ source: usbMic, target: ecSinkMon },
	];
	const graphOnly = AudioModel.visibleDevices([ecSource, rawMic, usbMic], links, {}, false, ecSource.id);
	same(graphOnly.map((d) => d.value), [ecSource.id, usbMic.id]);

	// Without echo_cancel_source, raw mic stays visible even if stale deviceMeta still says wrappedBy.
	const noEchoCancel = AudioModel.visibleDevices([rawMic, usbMic], links, meta, false, rawMic.id);
	same(noEchoCancel.map((d) => d.value), [rawMic.id, usbMic.id]);

	// Unplugged source stays visible if it is the current default.
	const unpluggedDefault = AudioModel.visibleDevices([ecSource, unpluggedMic], [], meta, false, unpluggedMic.id);
	same(unpluggedDefault.map((d) => d.value), [ecSource.id, unpluggedMic.id]);
});

test("AudioModel.cleanDeviceLabel strips PCI/bus boilerplate and ALSA profile suffixes while preserving meaningful labels", () => {
	for (const [raw, want] of [
		["Built-in Audio Analog Stereo", "Built-in Audio"],
		["Built-in Audio Digital Stereo (IEC958)", "Built-in Audio (IEC958)"],
		["GA106 High Definition Audio Controller Digital Stereo (HDMI)", "GA106 (HDMI)"],
		["Renoir Radeon High Definition Audio Controller Digital Stereo (HDMI 2)", "Renoir Radeon (HDMI 2)"],
		["Navi 21/23 HDMI/DP Audio Controller Digital Stereo (HDMI)", "Navi 21/23 (HDMI)"],
		["Family 17h/19h/1ah HD Audio Controller Analog Stereo", "HD Audio"],
		["Family 17h (Models 10h-1fh) HD Audio Controller Analog Stereo", "HD Audio"],
		["HD-Audio Generic Digital Stereo (HDMI)", "HDMI"],
		["Alder Lake-P High Definition Audio Controller Speaker + Headphones", "Alder Lake-P Speaker + Headphones"],
		["Tiger Lake-LP Smart Sound Technology Audio Controller Digital Microphone", "Tiger Lake-LP Digital Microphone"],
		["USB Audio (0000:00:1f.3) (rev a1) Analog Mono", "USB Audio"],
		["alsa_output.usb-Logitech_PRO_X-00.analog-stereo", "Logitech PRO X"],
		["Built-in Mic (Noise Canceled)", "Built-in Mic (Noise Canceled)"],
		["Sony WH-1000XM5", "Sony WH-1000XM5"],
		["", ""],
	]) assert.equal(AudioModel.cleanDeviceLabel(raw), want, raw);

	// visibleDevices applies cleanDeviceLabel to PipeWire sink/source descriptions.
	const hdmi = { id: 10, name: "alsa_output.pci-0000_01_00.1.hdmi-stereo", description: "GA106 High Definition Audio Controller Digital Stereo (HDMI)", audio: {}, isStream: false, isSink: true };
	same(AudioModel.visibleDevices([hdmi], [], {}, true, 10).map((d) => d.label), ["GA106 (HDMI)"]);
});

test("AudioModel keeps stream and MPRIS player ordering strictly stable across playback and recency changes", () => {
	// Streams stay sorted by stable app identity (case-insensitive title, then PipeWire ID)
	// regardless of input order, playing state, or duplicate browser tabs.
	const spotify = mkStream(42, "spotify", { "application.name": "Spotify" });
	const ardiaTab2 = mkStream(105, "chromium", { "application.name": "Ardia" });
	const ardiaTab1 = mkStream(50, "chromium", { "application.name": "Ardia" });
	const mpv = mkStream(70, "mpv", { "application.name": "mpv" });
	const fallback = mkStream(12, "GameAudio", {});
	const raw = [spotify, ardiaTab2, mpv, null, ardiaTab1, fallback];
	const wantStreamIds = [50, 105, 12, 70, 42];
	same(AudioModel.sortStreams(raw).map((n) => n.id), wantStreamIds);
	same(AudioModel.sortStreams([mpv, fallback, spotify, ardiaTab1, ardiaTab2]).map((n) => n.id), wantStreamIds);
	// Input array is not mutated.
	assert.equal(raw[0], spotify);
	same(AudioModel.sortStreams(null), []);

	// MPRIS players stay sorted by stable identity + D-Bus name regardless of playing state or MRU recency.
	const pSpotifyPlaying = mkPlayers.spotify(true);
	const pArdia2 = mkPlayers.browser(false, 200);
	const pArdia1 = mkPlayers.browser(false, 100);
	const pVlc = mkPlayers.vlc(false);
	const wantPlayerDbus = [pArdia1.dbusName, pArdia2.dbusName, pSpotifyPlaying.dbusName, pVlc.dbusName];
	same(AudioModel.sortPlayers([pSpotifyPlaying, pVlc, pArdia2, pArdia1]).map((p) => p.dbusName), wantPlayerDbus);

	// Flipping playback state from Spotify -> Ardia2 does not change display order.
	const pSpotifyPaused = mkPlayers.spotify(false);
	const pArdia2Playing = mkPlayers.browser(true, 200);
	same(AudioModel.sortPlayers([pArdia2Playing, pSpotifyPaused, pVlc, pArdia1]).map((p) => p.dbusName), wantPlayerDbus);

	// primaryMprisPlayer still picks actively playing first, then MRU when paused, then alphabetical fallback.
	assert.equal(AudioModel.primaryMprisPlayer([], {}), null);
	assert.equal(
		AudioModel.primaryMprisPlayer([pArdia1, pSpotifyPlaying], { [pArdia1.dbusName]: 99, [pSpotifyPlaying.dbusName]: 1 })?.dbusName,
		pSpotifyPlaying.dbusName
	);
	assert.equal(
		AudioModel.primaryMprisPlayer([pArdia1, pSpotifyPaused, pVlc], { [pArdia1.dbusName]: 1, [pSpotifyPaused.dbusName]: 7 })?.dbusName,
		pSpotifyPaused.dbusName
	);
	assert.equal(
		AudioModel.primaryMprisPlayer([pArdia2Playing, pSpotifyPlaying], { [pArdia2Playing.dbusName]: 10, [pSpotifyPlaying.dbusName]: 3 })?.dbusName,
		pArdia2Playing.dbusName
	);
	assert.equal(
		AudioModel.primaryMprisPlayer([pVlc, pSpotifyPaused, pArdia1], {})?.dbusName,
		pArdia1.dbusName
	);
});

test("SettingsModel gates performance profile on battery/degradation and cycles cleanly", () => {
	// Laptop on battery: skips performance (matches hardware Fn+Q).
	const onBat = SettingsModel.powerProfileOrder(true, true, false, false);
	same(onBat, ["power-saver", "balanced"]);
	assert.equal(SettingsModel.nextPowerProfile("balanced", onBat), "power-saver");
	assert.equal(SettingsModel.nextPowerProfile("power-saver", onBat), "balanced");
	// If unplugged while in performance, cycling drops cleanly to power-saver.
	assert.equal(SettingsModel.nextPowerProfile("performance", onBat), "power-saver");

	// Laptop plugged in (not degraded): includes performance.
	const onAc = SettingsModel.powerProfileOrder(true, true, true, false);
	same(onAc, ["power-saver", "balanced", "performance"]);
	assert.equal(SettingsModel.nextPowerProfile("power-saver", onAc), "balanced");
	assert.equal(SettingsModel.nextPowerProfile("balanced", onAc), "performance");
	assert.equal(SettingsModel.nextPowerProfile("performance", onAc), "power-saver");

	// Thermal/lap degradation excludes performance even on AC.
	same(SettingsModel.powerProfileOrder(true, true, true, true), ["power-saver", "balanced"]);

	// Desktop PC (no battery) with performance support includes performance.
	same(SettingsModel.powerProfileOrder(true, false, false, false), ["power-saver", "balanced", "performance"]);
	same(SettingsModel.powerProfileOrder(false, false, false, false), ["power-saver", "balanced"]);
});

// --- BatteryModel.js ---------------------------------------------------------
const BatteryModel = loadQmlJs("BatteryModel.js");

test("BatteryModel parses power probe output and keeps charger-online state authoritative", () => {
	same(BatteryModel.parseProbe("1\nCharging\n"), { chargerOnline: true, kernelStatus: "Charging" });
	same(BatteryModel.parseProbe("1\nNot charging\n"), { chargerOnline: true, kernelStatus: "Not charging" });
	same(BatteryModel.parseProbe("0\nDischarging\n"), { chargerOnline: false, kernelStatus: "Discharging" });
	same(BatteryModel.parseProbe(""), { chargerOnline: false, kernelStatus: "" });

	// Charger online overrides lagging or flickering Discharging/Unknown/empty kernel status,
	// while preserving Full and battery-care's Not charging.
	assert.equal(BatteryModel.deriveStatus("Discharging", true, false), "Charging");
	assert.equal(BatteryModel.deriveStatus("Unknown", true, false), "Charging");
	assert.equal(BatteryModel.deriveStatus("", true, false), "Charging");
	assert.equal(BatteryModel.deriveStatus("Charging", true, false), "Charging");
	assert.equal(BatteryModel.deriveStatus("Full", true, false), "Full");
	assert.equal(BatteryModel.deriveStatus("Not charging", true, false), "Not charging");

	// Unplug settling immediately reports Discharging while kernel status catches up.
	assert.equal(BatteryModel.deriveStatus("Charging", false, true), "Discharging");
	assert.equal(BatteryModel.deriveStatus("Not charging", false, true), "Discharging");
	assert.equal(BatteryModel.deriveStatus("Charging", false, false), "Charging");
	assert.equal(BatteryModel.deriveStatus("Discharging", false, false), "Discharging");
	assert.equal(BatteryModel.deriveStatus("", false, false), "");
});

test("BatteryModel tracks unplug settling and suppresses low-battery alerts while charging", () => {
	// Unplug from AC while kernel still reports Charging starts the settle window.
	same(BatteryModel.stepUnplugSettle(true, false, "Charging", false), { settling: true, timer: "restart" });
	// Intermediate Unknown/Not charging blips keep settling until Discharging arrives.
	same(BatteryModel.stepUnplugSettle(false, false, "Unknown", true), { settling: true, timer: "keep" });
	same(BatteryModel.stepUnplugSettle(false, false, "Discharging", true), { settling: false, timer: "stop" });
	// Re-plugging cancels settling immediately.
	same(BatteryModel.stepUnplugSettle(false, true, "Discharging", true), { settling: false, timer: "stop" });

	// Never warns when charger is online, not on battery, or battery is absent.
	assert.equal(BatteryModel.pendingLowLevel(true, false, true, 4, 101), 0);
	assert.equal(BatteryModel.pendingLowLevel(true, true, true, 4, 101), 0);
	assert.equal(BatteryModel.pendingLowLevel(false, true, false, 4, 101), 0);

	// Warns once at 10% and once at 5% when genuinely discharging without a charger.
	assert.equal(BatteryModel.pendingLowLevel(true, true, false, 10, 101), 10);
	assert.equal(BatteryModel.pendingLowLevel(true, true, false, 8, 10), 0);
	assert.equal(BatteryModel.pendingLowLevel(true, true, false, 5, 10), 5);
	assert.equal(BatteryModel.pendingLowLevel(true, true, false, 3, 5), 0);

	// Re-arms thresholds only after charging actually climbs above them.
	assert.equal(BatteryModel.rearmWarnedAt(4, 5), 5);
	assert.equal(BatteryModel.rearmWarnedAt(6, 5), 10);
	assert.equal(BatteryModel.rearmWarnedAt(10, 10), 10);
	assert.equal(BatteryModel.rearmWarnedAt(11, 10), 101);
	assert.equal(BatteryModel.rearmWarnedAt(11, 5), 101);
});

test("SettingsModel manages quick app press-to-bind conflict checks and optimistic rebind/removal", () => {
	const data = {
		reserved: ["B", "H", "J", "K", "L", "Q", "R"],
		freeKeys: ["A", "D", "T"],
		specials: [
			{ name: "calendar", title: "Calendar", key: "C", app: "Google Calendar" },
			{ name: "mail", title: "Mail", key: "E", app: "Gmail" },
		],
	};
	assert.equal(SettingsModel.quickAppKeyConflict(data, "calendar", "b"), "SUPER+SHIFT+B is reserved");
	assert.equal(SettingsModel.quickAppKeyConflict(data, "calendar", "e"), "Used by Mail");
	assert.equal(SettingsModel.quickAppKeyConflict(data, "calendar", "c"), "");
	assert.equal(SettingsModel.quickAppKeyConflict(data, "calendar", "t"), "");

	const rebound = SettingsModel.quickAppWithKey(data, "calendar", "t");
	same(rebound.specials.find((s) => s.name === "calendar").key, "T");
	same(rebound.freeKeys, ["A", "C", "D"]);
	// Original object is not mutated.
	same(data.specials[0].key, "C");

	const removed = SettingsModel.quickAppWithout(rebound, "mail");
	same(removed.specials.map((s) => s.name), ["calendar"]);
	same(removed.freeKeys, ["A", "C", "D", "E"]);
});

// --- DebugLogModel.js --------------------------------------------------------
const DebugLog = loadQmlJs("DebugLogModel.js");

test("DebugLogModel.parseTail orders newest-first, coalesces duplicates, skips corrupt lines, and respects bounds", () => {
	const nowMs = new Date(2026, 11, 26, 22, 45, 0).getTime();
	const tsSameDay1 = new Date(2026, 11, 26, 22, 30, 5).toISOString();
	const tsSameDay2 = new Date(2026, 11, 26, 22, 34, 9).toISOString();
	const tsPrevDay = new Date(2026, 11, 25, 9, 7, 0).toISOString();

	const raw = [
		'{"truncated": true', // simulated partial first line from byte-bounded tail
		"",
		"not json at all",
		"null",
		"[]",
		JSON.stringify({ ts: tsPrevDay, source: "hyprland", severity: "error", location: "look.lua:42", message: "attempt to index nil", fingerprint: "fp-hypr" }),
		JSON.stringify({ ts: tsSameDay1, source: "quickshell", severity: "warn", location: "Audio.qml:34", message: "Binding loop\ndetected", fingerprint: "fp-qs" }),
		JSON.stringify({ ts: tsSameDay2, source: "quickshell", severity: "warn", location: "Audio.qml:34", message: "Binding loop detected", fingerprint: "fp-qs" }),
		JSON.stringify({ ts: "bad-date", source: "", severity: "critical", location: "", raw: "fallback raw message" }),
		JSON.stringify({ ts: tsSameDay2, source: "systemd", severity: "warn", location: "", message: "" }),
	].join("\n");

	const entries = DebugLog.parseTail(raw, 25, nowMs);
	assert.equal(entries.length, 3);
	// Newest first, with fallback source/message and empty timeLabel on invalid timestamp.
	assert.equal(entries[0].source, "system");
	assert.equal(entries[0].severity, "error");
	assert.equal(entries[0].message, "fallback raw message");
	assert.equal(entries[0].timeLabel, "");
	assert.equal(entries[0].count, 1);

	// Duplicate fingerprint coalesced with latest timestamp and count = 2.
	assert.equal(entries[1].key, "fp-qs");
	assert.equal(entries[1].count, 2);
	assert.equal(entries[1].ts, tsSameDay2);
	assert.equal(entries[1].timeLabel, "22:34:09");

	// Previous day timestamp includes short month + day.
	assert.equal(entries[2].key, "fp-hypr");
	assert.equal(entries[2].timeLabel, "Dec 25 09:07");

	// maxEntries caps distinct entries while still counting duplicates of kept entries.
	const capped = DebugLog.parseTail(raw, 2, nowMs);
	assert.equal(capped.length, 2);
	assert.equal(capped[1].count, 2);
});

test("DebugLogModel summarizes entries and formats Error watcher status subtitles", () => {
	same(DebugLog.summarizeEntries([
		{ severity: "error", count: 2 },
		{ severity: "warn", count: 3 },
	]), { errors: 2, warnings: 3, total: 5 });
	same(DebugLog.summarizeEntries([]), { errors: 0, warnings: 0, total: 0 });

	assert.equal(DebugLog.formatSummary(true, 0, 0), "Watching · no errors");
	assert.equal(DebugLog.formatSummary(false, 0, 0), "Off");
	assert.equal(DebugLog.formatSummary(true, 1, 0), "Watching · 1 error");
	assert.equal(DebugLog.formatSummary(true, 2, 1), "Watching · 2 errors, 1 warning");
	assert.equal(DebugLog.formatSummary(false, 0, 4), "Off · 4 warnings");
});

// --- LockHudModel.js ---------------------------------------------------------
const LockHudModel = loadQmlJs("LockHudModel.js");
const PowerModel = loadQmlJs("PowerModel.js");
const busctlJson = (rows) => JSON.stringify({ type: "a(ssssuu)", data: [rows] });

test("LockHudModel formats battery chip state and hides when battery is absent", () => {
	assert.equal(LockHudModel.formatBattery(false, 80, false, false, false), null);
	// Normal, warning, critical, and charging/plugged states (charging/plugged suppresses low tint).
	for (const [args, want] of [
		[[true, 76, false, false, false], { label: "76%", icon: "battery-medium", tone: "normal", percent: 76 }],
		[[true, 28, false, false, false], { label: "28%", icon: "battery-medium", tone: "warning", percent: 28 }],
		[[true, 8, false, false, false], { label: "8%", icon: "battery-medium", tone: "critical", percent: 8 }],
		[[true, 8, true, true, false], { label: "8%", icon: "zap", tone: "charging", percent: 8 }],
		[[true, 80, true, false, true], { label: "80%", icon: "shield", tone: "normal", percent: 80 }],
		[[true, 100, true, false, false], { label: "100%", icon: "plug", tone: "normal", percent: 100 }],
	]) same(LockHudModel.formatBattery(...args), want);
	// Out-of-range percentages clamp cleanly.
	assert.equal(LockHudModel.formatBattery(true, 104.6, false, false, false).label, "100%");
	assert.equal(LockHudModel.formatBattery(true, -5, false, false, false).label, "0%");
});

test("LockHudModel formats privacy-safe unread notification badge count", () => {
	for (const [input, want] of [[0, ""], [-3, ""], [null, ""], [1, "1"], [99, "99"], [100, "99+"], [250, "99+"]])
		assert.equal(LockHudModel.formatUnreadCount(input), want);
});

test("LockHudModel formats privacy-safe AI-agent counts and unifies activity pill", () => {
	// Idle / zero / invalid counts stay hidden.
	for (const args of [[0, 0, 0], [-1, 0, 0], [null, undefined, NaN], [0, 0]])
		assert.equal(LockHudModel.formatAgentsBadge(...args), null);

	// Clean natural-English labels matching the existing working pill style.
	for (const [args, want] of [
		[[1, 0, 0], { label: "1 agent working", tone: "working", pulsing: true }],
		[[2, 0, 3], { label: "2 agents working", tone: "working", pulsing: true }],
		[[0, 1, 0], { label: "1 agent needs you", tone: "warning", pulsing: false }],
		[[0, 2, 1], { label: "2 agents need you", tone: "warning", pulsing: false }],
		[[1, 1, 0], { label: "1 needs you · 1 working", tone: "warning", pulsing: true }],
		[[3, 2, 4], { label: "2 needs you · 3 working", tone: "warning", pulsing: true }],
		[[0, 0, 1], { label: "1 agent done", tone: "done", pulsing: false }],
		[[0, 0, 2], { label: "2 agents done", tone: "done", pulsing: false }],
		[[1.9, 0.2, 2.7], { label: "1 agent working", tone: "working", pulsing: true }],
	]) same(LockHudModel.formatAgentsBadge(...args), want);

	// Unified activity pill: active agents replace duplicate sleep-blocker chip; active
	// sleep blocker wins over passive done count; falls back to workingLabel when idle.
	same(LockHudModel.formatActivity("T3 Code working", 1, 0, 0, false), { label: "1 agent working", tone: "working", pulsing: true });
	same(LockHudModel.formatActivity("T3 Code working", 1, 1, 0, false), { label: "1 needs you · 1 working", tone: "warning", pulsing: true });
	same(LockHudModel.formatActivity("sysupdate working", 0, 0, 1, false), { label: "sysupdate working", tone: "working", pulsing: true });
	same(LockHudModel.formatActivity("sysupdate working", 0, 0, 1, true), { label: "1 agent done", tone: "done", pulsing: false });
	same(LockHudModel.formatActivity("T3 Code working", 0, 0, 0, false), { label: "T3 Code working", tone: "working", pulsing: true });
	assert.equal(LockHudModel.formatActivity("T3 Code working", 0, 0, 0, true), null);
});

test("LockHudModel formats logind sleep-block inhibitors and ignores delay and awake idle locks", () => {
	const working = (raw) => LockHudModel.formatWorkingLabel(PowerModel.parseSleepBlockers(raw).blockers);
	const idleOnly = busctlJson([
		["sleep", "hypridle", "Delay sleep", "delay", 1000, 2624],
		["idle:handle-lid-switch", "awake", "Awake mode", "block", 1000, 1075090],
		["shutdown", "Chromium", "Saving state", "delay", 1000, 97944],
	]);
	for (const raw of [idleOnly, "", "not-json"]) assert.equal(working(raw), "");

	assert.equal(working(busctlJson([
		["sleep", "NetworkManager", "Pause networks", "delay", 0, 475],
		["idle:handle-lid-switch", "awake", "Awake mode", "block", 1000, 1075090],
		["sleep", "T3 Code", "Agents are working", "block", 1000, 2218601],
		["sleep:idle", "t3 code", "Duplicate case-insensitive", "block", 1000, 2218602],
	])), "T3 Code working");

	assert.equal(working(busctlJson([
		["sleep", "T3 Code", "Agents are working", "block", 1000, 10],
		["handle-lid-switch:sleep", "Backup", "Syncing snapshot", "block", 1000, 11],
	])), "T3 Code +1 working");

	const longName = busctlJson([["sleep", "Very Long Background Worker Name", "Busy", "block", 1000, 12]]);
	assert.equal(working(longName), "Very Long Backgroun… working");
});

test("LockHudModel extracts multi-layout keyboard short codes and hides single-layout setups", () => {
	// Single-layout keyboards stay completely hidden.
	const single = JSON.stringify({
		keyboards: [
			{ name: "kanata", layout: "pl", active_layout_index: 0, active_keymap: "Polish", main: true },
		],
	});
	assert.equal(LockHudModel.parseKeyboardLayout(single), null);
	assert.equal(LockHudModel.parseKeyboardLayout(""), null);
	assert.equal(LockHudModel.parseKeyboardLayout("{}"), null);

	// Multi-layout keyboard reports short code for the active index (EN / PL).
	const dualEn = JSON.stringify({
		keyboards: [
			{ name: "video-bus", layout: "pl", active_layout_index: 0, active_keymap: "Polish", main: false },
			{ name: "kanata", layout: "us,pl", active_layout_index: 0, active_keymap: "English (US)", main: true },
		],
	});
	same(LockHudModel.parseKeyboardLayout(dualEn), {
		code: "EN",
		keymap: "English (US)",
		count: 2,
	});

	const dualPl = JSON.stringify({
		keyboards: [
			{ name: "kanata", layout: "us,pl", active_layout_index: 1, active_keymap: "Polish", main: true },
		],
	});
	same(LockHudModel.parseKeyboardLayout(dualPl), {
		code: "PL",
		keymap: "Polish",
		count: 2,
	});

	// Multiple English layouts disambiguate instead of collapsing both to EN.
	assert.equal(LockHudModel.layoutShortCode("us", "English (US)", ["us", "gb"]), "US");
	assert.equal(LockHudModel.layoutShortCode("gb", "English (UK)", ["us", "gb"]), "GB");
	assert.equal(LockHudModel.layoutShortCode("us(colemak)", "English (Colemak)", ["us(colemak)", "de"]), "EN");
	assert.equal(LockHudModel.layoutShortCode("ara", "Arabic", ["us", "ara"]), "AR");
	assert.equal(LockHudModel.layoutShortCode("latam", "Spanish (Latin American)", ["us", "latam"]), "ES");
});

// --- PowerModel.js -----------------------------------------------------------

test("PowerModel.parseSleepBlockers filters to sleep block inhibitors and rejects invalid payloads", () => {
	const sample = busctlJson([
		["sleep", "NetworkManager", "Network needs to turn off", "delay", 0, 475],
		["sleep", "hypridle", "Hypridle wants to delay sleep", "delay", 1000, 2624],
		["idle:handle-lid-switch", "awake", "Awake mode", "block", 1000, 1075090],
		["shutdown", "Chromium", "Saving browser state", "block", 1000, 97944],
		["sleep", "T3 Code", "Agents are working", "block", 1000, 2218601],
		["sleep:shutdown", "Claude Code", "", "block", 1000, 2218999],
	]);

	const parsed = PowerModel.parseSleepBlockers(sample);
	assert.equal(parsed.ok, true);
	same(parsed.blockers.map((b) => ({ who: b.who, why: b.why, label: b.label, pid: b.pid })), [
		{ who: "T3 Code", why: "Agents are working", label: "T3 Code: Agents are working", pid: 2218601 },
		{ who: "Claude Code", why: "", label: "Claude Code", pid: 2218999 },
	]);
	for (const [blockers, want] of [
		[parsed.blockers, "T3 Code & Claude Code"],
		[[], ""],
		[[{ who: "T3 Code" }, { who: "T3 Code" }], "T3 Code"],
		[[{ who: "A" }, { who: "B" }, { who: "C" }, { who: "D" }], "A, B & 2 more"],
	]) assert.equal(PowerModel.summarizeBlockers(blockers), want);

	// Malformed or empty output returns ok:false so transient probe errors never look clear.
	for (const bad of ["", "not-json", "{}"]) same(PowerModel.parseSleepBlockers(bad), { ok: false, blockers: [] });
});

test("PowerModel debounces firing across 2 clear polls and guards cancel/re-queue generations", () => {
	const t3 = [{ who: "T3 Code", why: "Agents are working", label: "T3 Code: Agents are working" }];
	let st = PowerModel.createState();

	// Non-deferrable actions are rejected.
	assert.equal(PowerModel.queue(st, "lock").ok, false);
	assert.equal(PowerModel.queue(st, "logout").ok, false);

	// Queue suspend; generation advances.
	const q = PowerModel.queue(st, "suspend", t3);
	assert.equal(q.ok, true);
	st = q.state;
	const qGen = st.generation;
	assert.equal(st.pendingAction, "suspend");

	// Stale probe from before queue is dropped.
	const staleBefore = PowerModel.applyPoll(st, qGen - 1, true, []);
	assert.equal(staleBefore.stale, true);
	assert.equal(staleBefore.fire, "");

	// 1st clear poll does not fire yet (debounces gaps between agent turns).
	let p = PowerModel.applyPoll(st, qGen, true, []);
	assert.equal(p.stale, false);
	assert.equal(p.fire, "");
	assert.equal(p.state.clearPolls, 1);
	st = p.state;

	// Transient probe failure resets clearPolls instead of firing.
	p = PowerModel.applyPoll(st, qGen, false, []);
	assert.equal(p.fire, "");
	assert.equal(p.state.clearPolls, 0);
	st = p.state;

	// Blocker returning resets debounce counter.
	p = PowerModel.applyPoll(st, qGen, true, []);
	st = p.state;
	assert.equal(st.clearPolls, 1);
	p = PowerModel.applyPoll(st, qGen, true, t3);
	st = p.state;
	assert.equal(st.clearPolls, 0);

	// Cancel invalidates in-flight probes from qGen.
	const c = PowerModel.cancel(st);
	assert.equal(c.cancelled, "suspend");
	st = c.state;
	assert.equal(st.pendingAction, "");
	const afterCancel = PowerModel.applyPoll(st, qGen, true, []);
	assert.equal(afterCancel.stale, true);
	assert.equal(afterCancel.fire, "");

	// Re-queue reboot and pass 2 consecutive clear polls -> fires once atomically.
	const q2 = PowerModel.queue(st, "reboot", t3);
	st = q2.state;
	const rGen = st.generation;
	st = PowerModel.applyPoll(st, rGen, true, []).state;
	const fired = PowerModel.applyPoll(st, rGen, true, []);
	assert.equal(fired.stale, false);
	assert.equal(fired.fire, "reboot");
	assert.equal(fired.state.pendingAction, "");
	// A duplicate late poll with rGen cannot fire a second time.
	const dup = PowerModel.applyPoll(fired.state, rGen, true, []);
	assert.equal(dup.stale, true);
	assert.equal(dup.fire, "");
});

test("PowerModel.executionPlan locks before forced suspend and skips hyprshutdown while locked", () => {
	for (const [args, want] of [
		[["suspend", false, true], { mode: "suspend", lockFirst: true, command: ["systemctl", "suspend", "-i", "--no-ask-password"] }],
		[["suspend", true, true], { mode: "suspend", lockFirst: false, command: ["systemctl", "suspend", "-i", "--no-ask-password"] }],
		[["reboot", true, false], { mode: "direct", command: ["systemctl", "reboot", "--no-wall"] }],
		[["poweroff", true, false], { mode: "direct", command: ["systemctl", "poweroff", "--no-wall"] }],
		[["reboot", false, false], { mode: "hyprshutdown", postCmd: "systemctl reboot --no-wall" }],
	]) {
		const plan = PowerModel.executionPlan(...args);
		for (const [k, v] of Object.entries(want)) same(plan[k], v);
	}
	assert.equal(PowerModel.executionPlan("bogus", false, false), null);
});

console.log(`unit_js: ${passed} tests passed`);
