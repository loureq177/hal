import "../.."
import "../../widgets"
import "../../Search.js" as Search
import Quickshell
import QtQuick

// The apps, specials and commands by name, then settings and files; arithmetic. "/" lists only
// the commands. With nothing typed, all apps stay in a fixed alphabetical grid.
LauncherPane {
	id: pane

	readonly property string q: query.trim()
	readonly property bool commandsOnly: q.startsWith("/")
	readonly property var currentRow: list.items[list.currentIndex] ?? null
	readonly property var currentSetting: q !== "" ? (currentRow?.settingEntry ?? null) : null
	property bool active: false
	readonly property bool onBrightness: active && currentSetting?.id === "display:brightness"
	onOnBrightnessChanged: {
		Brightness.track("apps", onBrightness);
		if (onBrightness)
			Brightness.read();
	}
	Component.onDestruction: Brightness.track("apps", false)

	icon: commandsOnly ? "zap" : q.startsWith("=") ? "calculator" : "search"
	placeholder: "Search…"
	error: Settings.lastError
	hintsTitle: "Launcher"
	hints: !pane.visible ? []
		: pane.q === "" ? [["↵", "Launch"], ["/", "Commands"], ["=", "Calculate"], ["Del×2", "Hide app"]]
		: [["↵", currentSetting?.kind === "bool" ? "Toggle" : "Open"]].concat(
			currentRow?.path ? [["Ctrl+P", "Copy path"], ["Ctrl+↵", "Open in terminal"]] : [],
			Settings.canStep(currentSetting) ? (rowFocused ? [["←→", "Adjust"]] : [["↓", "Focus to adjust"]]) : [],
			currentSetting && Settings.changed(currentSetting) ? [["Ctrl+R", "Reset"]] : [],
			currentRow?.entry ? [["Del×2", "Hide app"]] : [])
	// Whole rows of tiles, as many as the launcher has room for: none cut at the bottom.
	preferredHeight: q === "" ? Math.min(list.preferredHeight, tileRoom.rows * list.tileHeight) : list.preferredHeight
	// What a command accepts after its name ("/timer ", "/theme "): its hint after the text.
	hint: {
		var typed = pane.q.toLowerCase().replace(/^\//, "");
		var c = Commands.all.find(c => c.hint && ((c.query ? c.query.trim().replace(/^\//, "") : c.id) === typed || c.name.toLowerCase() === typed));
		return c?.hint ?? "";
	}

	QtObject {
		id: tileRoom
		// A name's second line takes the tile's padding, not a row.
		readonly property int rows: Math.max(1, Math.round(Theme.listHeight / (list.tileContent + 20)))
	}
	// App tiles when browsing, or a focused steppable setting when searching: Left and Right act on them.
	grid: (q === "" && currentRow?.tiles !== undefined) || (rowFocused && Settings.canStep(currentSetting))

	function step(delta: int, repeat: bool): void {
		applyRows();
		if (q !== "")
			rowFocused = true;
		list.step(delta, repeat);
	}

	function stepColumn(delta: int, repeat: bool): void {
		applyRows();
		if (q === "") {
			list.stepTile(delta);
			return;
		}
		if (!rowFocused)
			return;
		var e = list.items[list.currentIndex]?.settingEntry ?? null;
		if (Settings.canStep(e))
			list.keepIndex(() => Settings.step(e, delta));
	}

	function activate(): void {
		applyRows();
		list.activate();
	}

	function resetValue(): void {
		applyRows();
		var e = list.items[list.currentIndex]?.settingEntry ?? null;
		if (e)
			list.keepIndex(() => Settings.reset(e));
	}

	function copyPath(): void {
		applyRows();
		var path = currentRow?.path ?? "";
		if (path === "")
			return;
		Quickshell.execDetached(["wl-copy", "--", path]);
		Panels.close("launcher");
	}

	function openInTerminal(): void {
		applyRows();
		var row = currentRow;
		if (!row?.path)
			return;
		var dir = row.folder ? row.path : row.path.replace(/\/[^/]+$/, "") || "/";
		Hypr.exec(["ghostty", "+new-window", "--working-directory=" + dir]);
		Panels.close("launcher");
	}

	function captureKey(event: var): bool {
		if ((event.modifiers & Qt.ControlModifier) && (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) && currentRow?.path) {
			if (!event.isAutoRepeat)
				openInTerminal();
			return true;
		}
		return false;
	}

	// Delete twice: the app picked leaves the launcher (Settings › Desktop brings it back).
	function removeValue(): void {
		var row = list.picked();
		if (!row?.entry || !removal.ask(row.armId, false))
			return;
		Prefs.hideApp(row.entry.id);
	}

	Confirm {
		id: removal
	}

	function opened(): void {
		active = true;
		rowFocused = false;
		allFiles = false;
		Settings.clearError();
		list.rewind();
	}

	function closed(): void {
		active = false;
		rowFocused = false;
		removal.reset();
	}

	// Desktop entries a special workspace stands for are listed as that special
	// instead, which opens the app where it lives.
	// Hidden ones too, at once: Quickshell reads a changed entry only as it starts.
	readonly property var apps: (DesktopEntries.applications.values ?? []).filter(e => !Prefs.specialByDesktop(e.id) && !Prefs.hiddenAppIds.includes(e.id)).map(e => {
		var label = e.name || e.id;
		return {
			label: label,
			// What it is when the name does not say (Amberol: Music Player); no comment sentences.
			subtitle: e.genericName && e.genericName !== label ? e.genericName : "",
			icon: e.icon,
			entry: e,
			usage: "app:" + e.id,
			armId: "app:" + e.id,
			run: () => Hypr.exec(Commands.entryCommand(e), e.workingDirectory)
		};
	}).concat(Prefs.specials.map(sp => ({
		label: sp.app,
		subtitle: sp.app !== sp.title ? sp.title : "",
		icon: (sp.desktop ? DesktopEntries.byId(sp.desktop)?.icon : "") || sp.appIcon || "",
		lineIcon: sp.icon,
		usage: "special:" + sp.name,
		keywords: [sp.name, sp.title, sp.keywords].join(" "),
		chord: sp.key ? "SUPER + SHIFT + " + String(sp.key).toUpperCase() : "",
		run: () => Hypr.toggleSpecial(sp.name)
	})))

	// Not per key: the headings come in rows, for "/" alone.
	readonly property var commands: Commands.all.map(c => {
		var title = Commands.label(c);
		return {
			id: c.id,
			cmd: c.id,
			label: title,
			subtitle: c.id !== title.toLowerCase() ? "/" + c.id : "",
			lineIcon: c.icon,
			group: c.group,
			usage: "cmd:" + c.id,
			desc: c.desc ?? "",
			argument: c.argument ?? "",
			keywords: [typeof c.desc === "string" ? c.desc : "", c.keywords].filter(k => k).join(" "),
			confirm: c.confirm,
			chord: c.bind ? Keybinds.chordFor(c.bind) : "",
			run: c.query ? () => {
				if (c.queryOptional && pane.q.toLowerCase() === c.query.trim().toLowerCase()) {
					c.run();
					return true;
				}
				pane.queryRequested(c.query);
				return false;
			} : c.run
		};
	})

	// The settings' pages, ranked with the apps: "appearance" finds the page, but a direct
	// setting match (like "wallpaper") is not buried behind a keyword-only page match.
	readonly property var settingPages: q.length < 2 || commandsOnly ? [] : Settings.pages.map(p => ({
		label: p.label,
		lineIcon: p.icon,
		page: true,
		pageKey: p.key,
		chevron: true,
		heading: "settings",
		desc: p.desc ?? "",
		keywords: p.keywords ?? "",
		run: () => {
			Panels.open("launcher", "settings", { section: p.key });
			return false;
		}
	}))

	// A bool flips here; the rest opens in the settings, Esc back to their list.
	readonly property var settingRows: {
		if (q.length < 2 || commandsOnly)
			return [];
		// Advanced's raw options only in the settings' own search: they are Hyprland's words.
		return Search.rank(Settings.entries.filter(e => e.section !== "advanced"), e => Search.settingScore(e, q, false)).slice(0, 4).map(e => ({
			label: e.label,
			subtitle: e.group,
			lineIcon: e.icon,
			heading: "settings",
			section: e.section,
			score: Search.settingScore(e, q, false),
			desc: e.desc ?? "",
			settingEntry: e,
			setting: Settings.rowValue(e),
			run: () => {
				if (e.kind === "bool") {
					list.keepIndex(() => Settings.set(e, !e.value));
					return false;
				}
				var lookMode = Settings.lookModeFor(e);
				if (lookMode !== "") {
					Panels.open("look", lookMode);
					return false;
				}
				Panels.open("launcher", "settings", { edit: e });
				return false;
			}
		}));
	}

	// Six files, every one after "Show all" while the search goes on.
	property bool allFiles: false

	// Home file & folder search via `fd`, debounced while typing.
	QtObject {
		id: files

		readonly property int limit: pane.allFiles ? 100000 : 6
		readonly property string query: !pane.commandsOnly && pane.q.length >= 2 && Search.calculate(pane.q) === null ? pane.q : ""
		readonly property string home: Quickshell.env("HOME")
		readonly property var skipped: [".git", ".cache", "Cache", "Code Cache", ".venv", "node_modules", "__pycache__", ".ruff_cache", ".pytest_cache", ".local/bin", ".local/share", ".local/lib", ".local/state", ".var", ".config/mozilla", ".config/chromium",
			"*.aux", "*.bbl", "*.bcf", "*.blg", "*.fdb_latexmk", "*.fls", "*.lof", "*.lot", "*.toc", "*.out", "*.run.xml", "*.synctex.gz", "*.pyc", "*.o"]
		readonly property var words: query.trim().toLowerCase().split(/\s+/).filter(w => w !== "")
		property var paths: []
		property string found: ""
		property bool failed: false
		readonly property bool searching: wanted !== "" && found !== wanted && !failed
		readonly property string wanted: words.join(" ")

		function iconFor(name: string, folder: bool): string {
			if (folder)
				return "folder";
			var ext = name.includes(".") ? name.split(".").pop().toLowerCase() : "";
			if (ext === "pdf")
				return "application-pdf";
			if (["png", "jpg", "jpeg", "webp", "gif", "svg", "bmp", "heic"].includes(ext))
				return "image-x-generic";
			if (["mp4", "mkv", "webm", "mov", "avi"].includes(ext))
				return "video-x-generic";
			if (["mp3", "flac", "ogg", "opus", "wav", "m4a"].includes(ext))
				return "audio-x-generic";
			if (["zip", "tar", "gz", "xz", "zst", "7z", "rar"].includes(ext))
				return "package-x-generic";
			return "text-x-generic";
		}

		onWantedChanged: {
			if (wanted !== "") {
				searchSoon.restart();
				return;
			}
			searchSoon.stop();
			fd.cancel();
			paths = [];
			found = "";
			failed = false;
		}

		property Timer searchSoon: Timer {
			interval: 60
			onTriggered: {
				var key = files.wanted;
				var tokens = files.words.slice();
				if (key === "" || tokens.length === 0) {
					files.paths = [];
					files.found = "";
					files.failed = false;
					return;
				}
				fdProc.run(Search.fdArgs(tokens, files.home, files.skipped), {
					done: (code, out) => {
						if (key !== files.wanted)
							return;
						files.failed = code !== 0 && code !== 1;
						files.paths = out.split("\n").filter(l => l !== "").map(p => {
							var folder = p.endsWith("/");
							var rel = (folder ? p.slice(0, -1) : p).replace(/^\.\//, "");
							var full = rel.startsWith("/") ? rel : files.home + "/" + rel;
							var parts = rel.split("/");
							var hidden = parts.slice(0, -1).some(x => x.startsWith("."));
							return { full: full, rel: rel, low: rel.toLowerCase(), name: parts[parts.length - 1], depth: parts.length, folder: folder, hidden: hidden };
						});
						files.found = key;
					},
				});
			}
		}

		property CommandRunner fd: CommandRunner {
			id: fdProc
			mode: "replace"
		}

		readonly property var matches: {
			if (words.length === 0)
				return [];
			var scored = [];
			for (var p of paths) {
				if (!words.every(w => p.low.includes(w)))
					continue;
				var best = 3;
				for (var w of words) {
					var s = Search.fieldScore(p.name, w);
					if (s !== -1)
						best = Math.min(best, s);
				}
				scored.push(Object.assign({ score: best }, p));
			}
			scored.sort((a, b) => a.hidden - b.hidden || a.score - b.score || a.depth - b.depth || a.name.length - b.name.length || (a.rel < b.rel ? -1 : a.rel > b.rel ? 1 : 0));
			return scored;
		}

		readonly property var items: matches.slice(0, limit).map(f => ({
			label: f.name,
			subtitle: f.rel.includes("/") ? "~/" + f.rel.slice(0, f.rel.length - f.name.length - 1) : "~",
			icon: files.iconFor(f.name, f.folder),
			heading: "files",
			path: f.full,
			folder: f.folder,
			run: () => Hypr.exec(["xdg-open", f.full])
		}))
	}

	// A key changes the rows up to four times (query, settings, files): the list is made
	// once, after them. Files come in after the keypress: the row picked stays.
	property bool rowsStale: false
	onRowsChanged: {
		rowsStale = true;
		Qt.callLater(applyRows);
	}

	function applyRows(): void {
		if (!rowsStale)
			return;
		rowsStale = false;
		if (rows === null)
			return;
		var index = list.currentIndex;
		list.items = rows;
		list.currentIndex = Math.max(0, Math.min(index, list.count - 1));
	}
	Component.onCompleted: {
		if (rows !== null)
			list.items = rows;
	}
	onQueryChanged: {
		rowFocused = false;
		removal.reset();
		if (files.query === "")
			allFiles = false;
		list.reset();
	}

	ResultList {
		id: list
		anchors.fill: parent
		emptyText: files.searching ? "Searching files…" : "Nothing matches"
		emptyIcon: files.searching ? "" : "search"
		armedId: removal.armed
		armedText: "Delete again to hide"
		tilesPerRow: 7
		tileHeight: Math.floor(Theme.listHeight / tileRoom.rows)
		tileLines: 2
	}

	readonly property var rows: {
		if (!pane.visible)
			return null;
		var timerSecs = Search.timerSeconds(pane.q);
		var timer = timerSecs > 0 ? [{
			label: "Timer " + Search.spokenDuration(timerSecs),
			subtitle: Modes.timerLeft > 0 ? "Replaces the " + Modes.timerText(Modes.timerLeft) + " left" : "",
			lineIcon: "timer",
			accent: true,
			run: () => Commands.hal(["timer", timerSecs + "s"])
		}] : [];
		var focusSecs = Search.focusSeconds(pane.q);
		var focus = focusSecs > 0 ? [{
			label: "Focus for " + Search.spokenDuration(focusSecs),
			subtitle: Modes.focusLeft > 0 ? "Replaces the " + Modes.timerText(Modes.focusLeft) + " left" : "",
			lineIcon: "bell-off",
			accent: true,
			run: () => Modes.focusFor(focusSecs / 60, 0)
		}] : [];
		var nowMatch = /^\/?now\s+(.+)$/i.exec(pane.q);
		var nowArg = nowMatch ? nowMatch[1].trim() : "";
		var nowHead = nowArg.split(/\s+/)[0] || "";
		var nowRow = nowArg !== "" && !Search.isNowSubcommand(nowHead) ? [{
			label: "Now: " + nowArg,
			subtitle: Modes.nowText !== "" ? "Replaces " + Modes.nowText : "Pin in the top bar",
			lineIcon: "target",
			accent: true,
			run: () => Modes.setNow(nowArg)
		}] : [];
		var nextMatch = /^\/?next\s+(.+)$/i.exec(pane.q);
		var nextRow = nextMatch && nextMatch[1].trim() !== "" ? [{
			label: "Queue next: " + nextMatch[1].trim(),
			subtitle: "Adds to Next queue",
			lineIcon: "plus",
			accent: true,
			run: () => Modes.addNext(nextMatch[1].trim())
		}] : [];
		var synthetic = timer.concat(focus, nowRow, nextRow);
		if (pane.q === "/")
			return pane.commands.map(c => Object.assign({ heading: c.group }, c));
		if (pane.commandsOnly) {
			var slash = synthetic.length === 0 ? Search.parseSlashCommand(pane.q, Commands.cliCommands) : null;
			var slashRow = [];
			if (slash && (slash.args.length > 0 || !Commands.get(slash.cmd))) {
				var powerCmd = slash.powerAction !== "" ? Commands.get(slash.powerAction) : null;
				var matchedCmd = powerCmd ?? Commands.get(slash.cmd);
				slashRow = [{
					label: slash.display,
					subtitle: powerCmd ? Commands.label(powerCmd) : (slash.terminal ? "Run in terminal" : "Run command"),
					lineIcon: matchedCmd?.icon ?? "terminal",
					confirm: powerCmd ? powerCmd.confirm : slash.confirm,
					accent: true,
					run: powerCmd ? powerCmd.run
						: slash.terminal ? () => Commands.halTerminal(slash.argv)
						: slash.afterClose ? () => Commands.afterClose([Commands.localBin + "hal"].concat(slash.argv))
						: () => Commands.hal(slash.argv)
				}];
			}
			return synthetic.concat(slashRow, Search.rank(pane.commands, it => Search.itemScore(it, pane.q.substring(1).trim())));
		}
		var calc = Search.calculate(pane.q);
		var byName = (a, b) => a.label.localeCompare(b.label);
		// With nothing typed, all apps in a fixed alphabetical grid.
		if (pane.q === "") {
			var all = pane.apps.map(it => Object.assign({}, it, { subtitle: "" })).sort(byName);
			return Array.from({ length: Math.ceil(all.length / list.tilesPerRow) },
				(_, i) => ({ label: "", heading: "", tiles: all.slice(i * list.tilesPerRow, (i + 1) * list.tilesPerRow) }));
		}
		// Apps, commands and settings each under its heading; commands always stay above
		// settings, and apps lead when they match at least as well. Files last.
		// A setting page matched only by a keyword yields when one of its own settings matched directly.
		var ql = pane.q.toLowerCase();
		var directSections = new Set(pane.settingRows.filter(r => Search.fieldScore(r.label, ql) !== -1).map(r => r.section));
		var pages = pane.settingPages.filter(p => Search.fieldScore(p.label, ql) !== -1 || !directSections.has(p.pageKey));
		var byUse = (a, b) => Prefs.usageScore(b.usage) - Prefs.usageScore(a.usage) || byName(a, b);
		var appScore = it => it.entry ? Search.appScore(it.entry, pane.q) : Search.itemScore(it, pane.q);
		var pageScore = it => Search.matchScore([[it.label, 0], [it.keywords, 6]], pane.q);
		var apps = Search.rank(pane.apps, appScore, byUse);
		var commands = Search.rank(pane.commands, it => Search.itemScore(it, pane.q), byUse);
		var cmdLabels = new Set(commands.map(c => c.label.toLowerCase()));
		var dedupSettingRows = pane.settingRows.filter(r => !cmdLabels.has(r.label.toLowerCase()));
		var settingPages = Search.rank(pages, pageScore);
		var settingsRows = settingPages.concat(dedupSettingRows);
		var appsScore = apps.length ? appScore(apps[0]) : 99;
		var commandsScore = commands.length ? Search.itemScore(commands[0], pane.q) : 99;
		var settingsScore = Math.min(settingPages.length ? pageScore(settingPages[0]) : 99,
			dedupSettingRows.length ? dedupSettingRows[0].score : 99);
		var groups = [
			{ heading: "apps", rows: apps, score: appsScore },
			{ heading: "commands", rows: commands, score: commandsScore },
			{ heading: "settings", rows: settingsRows, score: settingsScore }
		].map((g, order) => Object.assign(g, { order: order })).filter(g => g.rows.length > 0);
		groups.sort((a, b) => a.score - b.score || a.order - b.order);
		var titled = groups.length > 1 || files.items.length > 0;
		var matches = [].concat(...groups.map(g => g.rows.map(r => Object.assign({}, r, { heading: titled ? g.heading : "" }))));
		return synthetic.concat(calc === null ? [] : [{
			label: "= " + calc,
			lineIcon: "calculator",
			accent: true,
			run: () => Quickshell.execDetached(["wl-copy", calc])
		}]).concat(matches, files.items, files.matches.length > files.items.length ? [{
			label: "Show all " + files.matches.length + " files",
			lineIcon: "folder",
			heading: "files",
			run: () => {
				pane.allFiles = true;
				return false;
			}
		}] : []);
	}
}
