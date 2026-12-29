import "../.."
import "../../widgets"
import "../../Search.js" as Search
import QtQuick
import QtQuick.Layouts

// Fixed 2-column master-detail Settings: left category rail previews the selected category's
// settings live on the right. ← / Ctrl+H always returns from column 2 to categories (even on
// sliders/toggles), while Enter / → / Ctrl+L activates or opens slider adjustment (↑/↓ and
// Ctrl+H/L live step, type exact value), Ctrl+R resets, and typing searches all.
LauncherPane {
	id: pane

	// "browse" the settings, "choose" from choices of `editing`, "type" an exact value,
	// "bind" a Quick App shortcut key, or "arrange" the screens.
	property string mode: "browse"
	property var editing: null
	readonly property string firstSection: Settings.pages[0]?.key ?? "displays"
	// Active category key from Settings.pages or "changed".
	property string section: firstSection
	// Where browsing was before entering a submode, to restore on leave().
	property string browseQuery: ""
	property int browseIndex: 0
	// Section opened with a back route on Panels.returnTo.
	property string returnSection: ""
	property bool active: false

	readonly property string q: query.trim()
	readonly property string filterQuery: mode === "type" || mode === "bind" ? browseQuery.trim() : q
	readonly property bool searching: mode === "browse" && q !== ""
	readonly property bool showRail: mode === "browse" ? q === "" : browseQuery.trim() === ""
	readonly property bool railFocused: layout.railFocused
	readonly property var liveEditing: editing ? (Settings.entries.find(e => e.id === editing.id) ?? editing) : null
	readonly property var currentRow: !railFocused ? (list.items[list.currentIndex] ?? null) : null
	readonly property var current: mode === "browse" ? (currentRow?.entry ?? null) : liveEditing
	readonly property bool onBrightness: active && current?.id === "display:brightness"
	onOnBrightnessChanged: Brightness.track("settings", onBrightness)
	Component.onDestruction: Brightness.track("settings", false)

	// Hidden, not computed: volume/brightness ticks recreate Settings.entries.
	readonly property var changedEntries: visible ? Settings.entries.filter(e => Settings.changed(e)) : []
	readonly property var changedSections: {
		var map = {};
		for (const e of changedEntries)
			map[e.section] = true;
		return map;
	}
	readonly property var railItems: {
		var items = Settings.pages.map(p => ({
			key: p.key,
			label: p.label,
			icon: p.icon,
			dot: !!changedSections[p.key]
		}));
		if (changedEntries.length > 0) {
			items.push({
				key: "changed",
				label: "Changed",
				icon: "pencil",
				badge: String(changedEntries.length),
				accent: true,
				separatorBefore: true
			});
		}
		return items;
	}
	onRailItemsChanged: {
		if (section === "changed" && changedEntries.length === 0) {
			section = firstSection;
			if (mode === "browse")
				layout.focusRail();
		}
	}

	readonly property string footerDetail: {
		if (mode === "choose")
			return liveEditing?.desc ?? "";
		if (mode === "type") {
			if (!liveEditing)
				return "";
			if (liveEditing.section === "advanced")
				return Settings.describe(liveEditing);
			var r = Settings.range(liveEditing);
			return r !== "" ? "Range" + r : "";
		}
		if (mode === "bind")
			return liveEditing ? "Press A–Z for SUPER+SHIFT+<key> on " + liveEditing.label : "";
		if (railFocused) {
			if (section === "changed")
				return changedEntries.length + " customized " + (changedEntries.length === 1 ? "setting" : "settings");
			return Settings.page(section)?.desc ?? "";
		}
		if (!current)
			return currentRow?.desc ?? "";
		if (current.section === "advanced")
			return Settings.describe(current);
		return current.desc ?? "";
	}

	hintsTitle: mode === "arrange" ? "Settings · Arrange"
		: mode === "bind" ? "Settings · Bind"
		: mode === "choose" ? "Settings · Pick"
		: mode === "type" ? "Settings · Edit"
		: "Settings"

	hints: {
		if (!pane.visible)
			return [];
		var canReset = current !== null && Settings.changed(current);
		var list = [];
		if (mode === "arrange") {
			list = [
				{ key: "Arrows", label: "Move screen" },
				{ key: "Tab", label: "Next screen" },
				{ key: "↵", label: "Apply" },
				{ key: "Esc", label: "Cancel" }
			];
		} else if (mode === "bind") {
			list = [
				{ key: "A–Z", label: "Assign shortcut" },
				{ key: "Esc", label: "Cancel" }
			];
		} else if (mode === "choose") {
			list = [
				{ key: "↑↓", label: "Select" },
				{ key: "↵", label: "Pick" },
				{ key: "Esc", label: "Back" }
			];
		} else if (mode === "type") {
			if (Settings.canStep(liveEditing))
				list.push({ key: "↑↓", label: "Step value" });
			list.push({ key: "↵", label: "Apply" }, { key: "Esc", label: "Cancel" });
		} else if (railFocused) {
			list = [
				{ key: "→ / ↵", label: "Open section" },
				{ key: "↑↓", label: "Browse" },
				{ key: "Tab", label: "Switch column" }
			];
		} else if (!current) {
			if (showRail)
				list.push({ key: "←", label: "Categories" });
			if (currentRow)
				list.push({ key: "↵", label: "Open" });
		} else {
			if (showRail)
				list.push({ key: "←", label: "Categories" });
			if (current.kind === "bool")
				list.push({ key: "↵", label: "Toggle" });
			else if (current.kind === "shortcut") {
				list.push({ key: "↵", label: "Rebind" });
				if (current.stepCustom)
					list.push({ key: "Ctrl+E", label: "Switch app" });
				if (current.remove)
					list.push({ key: "Del×2", label: "Remove" });
			} else if (Settings.hasSlider(current))
				list.push({ key: "↵", label: current.kind === "enum" ? "Pick" : "Adjust" });
			else if (current.kind === "arrange")
				list.push({ key: "↵", label: "Arrange" });
			else if (Settings.canStep(current))
				list.push({ key: "↵", label: current.kind === "enum" ? "List" : "Edit" });
			else
				list.push({ key: "↵", label: "Edit" });
		}
		if (canReset && mode !== "arrange" && mode !== "bind" && !railFocused)
			list.push({ key: "Ctrl+R", label: "Reset" });
		return list;
	}

	icon: mode === "browse" ? "settings" : mode === "arrange" ? "monitor" : mode === "bind" ? "keyboard" : "pencil"
	grid: mode === "arrange" ? true
		: mode === "bind" || mode === "type" ? false
		: q === ""
	editable: mode !== "arrange" && mode !== "bind"
	placeholder: mode === "arrange" ? "Arrange the screens"
		: mode === "bind" ? "Press A–Z for " + (editing?.label ?? "shortcut")
		: mode === "choose" ? "Filter " + (editing?.label ?? "").toLowerCase() + (editing?.customHint ? ", " + editing.customHint : "") + "…"
		: mode === "type" ? "Value for " + (editing?.label ?? "").toLowerCase() + (editing ? Settings.range(editing) : "")
		: !Settings.loaded ? "Loading settings…"
		: "Search all settings…"
	preferredHeight: showRail ? Theme.listHeight
		: mode === "arrange" ? 380
		: Math.min(Theme.listHeight, list.preferredHeight + layout.footerHeight)
	error: Settings.lastError
	canGoBack: mode !== "browse" || q !== "" || layout.focusPane === "list" || Panels.returnTo !== null

	function score(e: var): int {
		return Search.settingScore(e, filterQuery, true);
	}

	function selectSection(key: string): void {
		var wasSub = mode !== "browse";
		removal.reset();
		Settings.clearError();
		mode = "browse";
		editing = null;
		browseQuery = "";
		section = key;
		layout.focusRail();
		if (wasSub || query !== "")
			pane.queryRequested("");
	}

	function stepEditing(delta: int): void {
		var live = liveEditing;
		if (!live || !Settings.canStep(live))
			return;
		list.keepIndex(() => Settings.step(live, delta));
		syncTypeInput();
	}

	function syncTypeInput(): void {
		Qt.callLater(() => {
			var updated = pane.liveEditing;
			if (updated && pane.mode === "type") {
				pane.queryRequested(Settings.inputText(updated));
				pane.selectAllRequested();
			}
		});
	}

	function step(delta: int, repeat: bool): void {
		if (mode === "arrange")
			arrangement.move(0, delta);
		else if (mode !== "type")
			layout.step(delta, repeat);
	}

	function tab(delta: int, repeat: bool): void {
		if (mode === "arrange")
			arrangement.choose(delta);
		else if (mode !== "type")
			layout.tab(delta, repeat);
	}

	function stepColumn(delta: int, repeat: bool): void {
		if (mode === "arrange") {
			arrangement.move(delta, 0);
			return;
		}
		if (railFocused) {
			layout.stepColumn(delta, repeat);
			return;
		}
		if (repeat)
			return;
		if (delta < 0) {
			if (!layout.backToRail())
				back();
		} else {
			var row = list.items[list.currentIndex];
			if (row && !row.confirm)
				list.activate();
		}
	}

	function activate(): void {
		if (mode === "arrange") {
			if (arrangement.dirty) {
				if (arrangement.apart)
					return;
				Settings.arrange(arrangement.places());
			}
			leave();
			return;
		}
		if (mode === "type") {
			if (!Settings.commitText(liveEditing, query))
				return;
			leave();
			return;
		}
		if (railFocused) {
			layout.focusList();
			return;
		}
		list.activate();
	}

	function back(): bool {
		if (mode !== "browse") {
			leave();
		} else if (q !== "") {
			pane.queryRequested("");
		} else if (Panels.returnTo && section === returnSection) {
			returnSection = "";
			return Panels.goBack();
		} else if (layout.backToRail()) {
			return true;
		} else if (Panels.returnTo) {
			returnSection = "";
			return Panels.goBack();
		} else {
			return false;
		}
		return true;
	}

	function home(): bool {
		if (mode === "browse" && q === "" && layout.focusPane === "rail")
			return false;
		mode = "browse";
		editing = null;
		browseQuery = "";
		layout.focusRail();
		if (query !== "")
			pane.queryRequested("");
		return true;
	}

	function openSection(key: string): void {
		removal.reset();
		section = key;
		layout.focusPane = "list";
		pane.queryRequested("");
	}

	// From bare Finder search: open the setting's category focused on that row and enter its editor.
	function edit(e: var): void {
		section = e.section || firstSection;
		layout.focusPane = "list";
		pane.queryRequested("");
		Qt.callLater(() => {
			var i = list.items.findIndex(it => it.entry?.id === e.id);
			var idx = Math.max(0, i);
			list.currentIndex = idx;
			list.positionViewAtIndex(idx, ListView.Contain);
			var target = i >= 0 ? list.items[i].entry : e;
			enter(target);
		});
	}

	function resetValue(): void {
		if (!current)
			return;
		list.keepIndex(() => Settings.reset(current));
		if (mode === "type")
			syncTypeInput();
	}

	function editValue(): void {
		if (mode !== "browse" || railFocused || !current || current.readOnly)
			return;
		if (current.kind === "shortcut" && current.stepCustom)
			list.keepIndex(() => Settings.step(current, 1));
		else if (current.kind === "int" || current.kind === "float" || current.kind === "text" || current.kind === "color")
			enterSubmode("type", current, Settings.inputText(current));
		else if (current.kind === "enum" && Settings.hasSlider(current))
			enterSubmode("choose", current, "");
	}

	function removeValue(): void {
		if (mode !== "browse" || railFocused || !current?.remove)
			return;
		if (!removal.ask(current.id, false))
			return;
		var fn = current.remove;
		list.keepIndex(() => fn());
	}

	Confirm {
		id: removal
	}

	function opened(params): void {
		active = true;
		mode = "browse";
		editing = null;
		browseQuery = "";
		returnSection = "";
		Settings.clearError();
		Settings.refresh();
		Brightness.read();
		if (params?.edit) {
			edit(params.edit);
		} else {
			if (params?.section) {
				if (params.back)
					returnSection = String(params.section);
				openSection(String(params.section));
			} else {
				section = firstSection;
				layout.reset();
			}
			if (params?.query)
				pane.queryRequested(String(params.query));
		}
	}

	function closed(): void {
		active = false;
		mode = "browse";
		editing = null;
		browseQuery = "";
		returnSection = "";
		removal.reset();
	}

	function captureKey(event): bool {
		if (mode === "type") {
			if (event.key === Qt.Key_Backspace && query === "")
				return true;
			var ctrl = event.modifiers & Qt.ControlModifier;
			if (Settings.canStep(liveEditing)) {
				if (event.key === Qt.Key_Up || (ctrl && (event.key === Qt.Key_K || event.key === Qt.Key_L))
					|| (!ctrl && (event.key === Qt.Key_Plus || event.key === Qt.Key_Equal))) {
					stepEditing(1);
					return true;
				}
				if (event.key === Qt.Key_Down || (ctrl && (event.key === Qt.Key_J || event.key === Qt.Key_H))) {
					stepEditing(-1);
					return true;
				}
			}
			return false;
		}
		if (mode !== "bind")
			return false;
		if (event.key === Qt.Key_Escape) {
			Settings.clearError();
			leave();
			return true;
		}
		if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier))
			return true;
		if (event.key >= Qt.Key_A && event.key <= Qt.Key_Z) {
			var letter = String.fromCharCode(65 + (event.key - Qt.Key_A));
			if (letter === String(editing?.value ?? "").toUpperCase()) {
				Settings.clearError();
				leave();
				return true;
			}
			if (Settings.bindQuickAppKey(editing.name, letter))
				leave();
			return true;
		}
		return true;
	}

	function enterSubmode(nextMode: string, e: var, nextQuery): void {
		browseQuery = query;
		browseIndex = list.currentIndex;
		editing = e;
		if (nextMode === "arrange")
			arrangement.load();
		mode = nextMode;
		if (nextMode === "choose")
			list.currentIndex = 0;
		Settings.clearError();
		if (nextQuery !== undefined)
			pane.queryRequested(nextQuery);
		if (nextMode === "type")
			Qt.callLater(() => pane.selectAllRequested());
	}

	function enter(e: var): void {
		removal.reset();
		if (mode === "bind" || e.readOnly)
			return;
		if (e.directAdd) {
			list.keepIndex(() => Settings.set(e, e.directValue ?? e.id));
			return;
		}
		if (e.kind === "bool") {
			list.keepIndex(() => Settings.set(e, !e.value));
			return;
		}
		if (e.id === "screensaver:preview") {
			Panels.startScreensaver();
			return;
		}
		if (e.id === "actions:customize") {
			Panels.open("actions", "customize", {
				back: { panel: "launcher", mode: "settings", params: { section: section || "desktop" } }
			});
			return;
		}
		var lookMode = Settings.lookModeFor(e);
		if (lookMode !== "") {
			Panels.open("look", lookMode, {
				back: { panel: "launcher", mode: "settings", params: { section: section || "appearance" } }
			});
			return;
		}
		if (e.kind === "shortcut")
			enterSubmode("bind", e, undefined);
		else if (e.kind === "arrange")
			enterSubmode("arrange", e, "");
		else if (e.kind === "enum")
			enterSubmode("choose", e, "");
		else
			enterSubmode("type", e, Settings.inputText(e));
	}

	function pick(value: var): void {
		var live = liveEditing ?? editing;
		Settings.set(live, value);
		leave();
	}

	function leave(): void {
		var restoreQuery = browseQuery;
		var index = browseIndex;
		mode = "browse";
		editing = null;
		browseQuery = "";
		if (query !== restoreQuery)
			pane.queryRequested(restoreQuery);
		Qt.callLater(() => list.currentIndex = list.count > 0 ? Math.max(0, Math.min(index, list.count - 1)) : 0);
	}

	function actionRow(label: string, icon: string, run: var): var {
		return { label: label, lineIcon: icon, run: run };
	}

	// Quick jumps to network & Bluetooth pages when searching Settings.
	readonly property var actionLinks: [
		{ label: "Sound", subtitle: "Actions › Sound", lineIcon: "volume-2", chevron: true, keywords: "audio output input speakers headphones microphone mic", run: () => { Panels.open("actions", "sound"); return false; } },
		{ label: "Focus", subtitle: "Actions › Focus", lineIcon: "bell-off", chevron: true, keywords: "dnd do not disturb wallpaper black dim", run: () => { Panels.open("actions", "focus"); return false; } },
		{ label: "Network", subtitle: "Actions › Network", lineIcon: "wifi", chevron: true, keywords: "wifi wireless internet network dns vpn tailscale", run: () => { Panels.open("actions", "network"); return false; } },
		{ label: "Bluetooth", subtitle: "Actions › Bluetooth", lineIcon: "bluetooth", chevron: true, keywords: "bluetooth headphones devices pair", run: () => { Panels.open("actions", "bluetooth"); return false; } }
	]

	// Non-setting shortcuts shown at the top of specific categories while browsing.
	function extraRows(): var {
		if (section === "changed" && changedEntries.length > 0)
			return [Object.assign(actionRow("Undo all", "rotate-cw", () => {
				Settings.resetAll();
				return false;
			}), { confirm: "undo all", desc: "Restore every modified setting to its default", alwaysDesc: true })];
		if (section === "displays")
			return [Object.assign(actionRow("Font & text size", "type", () => {
				pane.openSection("appearance");
				Qt.callLater(() => pane.queryRequested("font size"));
				return false;
			}), { chevron: true, desc: "Shell and app font size sliders", alwaysDesc: true })];
		if (section === "keyboard")
			return [Object.assign(actionRow("Shortcuts", "keyboard", () => {
				Panels.open("launcher", "keys", { back: { panel: "launcher", mode: "settings", params: { section: "keyboard" } } });
				return false;
			}), { chevron: true, desc: "View every compositor and shell keybinding", alwaysDesc: true })];
		return [];
	}

	onSectionChanged: {
		removal.reset();
		list.rewind();
	}

	onQueryChanged: {
		removal.reset();
		if (mode === "arrange" && query !== "")
			pane.queryRequested("");
		else if (mode !== "type" && mode !== "bind")
			list.reset();
	}

	RailLayout {
		id: layout
		anchors.fill: parent
		railVisible: pane.showRail
		items: pane.railItems
		activeKey: pane.section
		listView: list
		railDimmed: pane.mode !== "browse"
		footerVisible: pane.mode !== "arrange"
		footerDetail: pane.footerDetail
		onPicked: key => pane.selectSection(key)

		// Compact sub-header shown inside the right pane when picking an enum choice.
		Item {
			id: chooseHeader
			visible: pane.mode === "choose" && pane.liveEditing !== null
			anchors.top: parent.top
			anchors.left: parent.left
			anchors.right: parent.right
			height: visible ? Theme.controlHeight + 6 : 0

			RowLayout {
				anchors.fill: parent
				anchors.bottomMargin: 6
				anchors.leftMargin: 4
				anchors.rightMargin: 8
				spacing: 8

				IconButton {
					compact: true
					icon: "chevron-left"
					iconSize: 16
					onClicked: pane.leave()
				}

				StyledText {
					Layout.fillWidth: true
					font.bold: true
					color: Theme.textMain
					elide: Text.ElideRight
					textFormat: Text.PlainText
					text: pane.liveEditing?.label ?? ""
				}

				StyledText {
					font.pixelSize: Theme.fontSizeSmall
					color: Theme.textDim
					textFormat: Text.PlainText
					text: pane.liveEditing ? Settings.rowValue(pane.liveEditing).display : ""
				}
			}

			Rectangle {
				anchors.left: parent.left
				anchors.right: parent.right
				anchors.bottom: parent.bottom
				height: 1
				color: Theme.tileBorder
			}
		}

		Arrangement {
			id: arrangement
			anchors.fill: parent
			visible: pane.mode === "arrange"
			onApplyRequested: pane.activate()
			onCancelRequested: pane.leave()
		}

		ResultList {
			id: list
			anchors.top: chooseHeader.bottom
			anchors.topMargin: chooseHeader.visible ? 4 : 0
			anchors.left: parent.left
			anchors.right: parent.right
			anchors.bottom: parent.bottom
			visible: pane.mode !== "arrange"
			focused: !pane.railFocused
			stackedDesc: pane.mode !== "choose"
			// Typing or binding owns the keyboard: hover and clicks on other rows must not move the selection or commit.
			enabled: pane.mode !== "type" && pane.mode !== "bind"
			armedId: removal.armed
			armedText: "Delete again to remove"
			onCurrentIndexChanged: removal.reset()
			onPointerPicked: {
				if (pane.mode === "browse" && pane.railFocused)
					layout.focusList();
			}

			// Displays and audio answer later than the keypress: keep selection steady.
			onRowsChanged: {
				if (rows === null)
					return;
				var index = currentIndex;
				items = rows;
				currentIndex = count > 0 ? Math.max(0, Math.min(index, count - 1)) : 0;
			}

			readonly property var rows: {
				if (!pane.visible)
					return null;
				if (pane.mode === "choose") {
					var liveEditing = pane.liveEditing;
					if (!liveEditing)
						return [];
					var activeVal = liveEditing.value;
					var typed = liveEditing.custom ? liveEditing.custom(pane.q) : undefined;
					var baseChoices = Array.isArray(liveEditing.choices) ? liveEditing.choices : [];
					var choices = typed !== undefined && !baseChoices.some(c => c.value === typed)
						? baseChoices.concat([{ label: liveEditing.customLabel ? liveEditing.customLabel(typed) : String(typed), value: typed }])
						: baseChoices;
					var ranked = Search.rank(choices, c => typed !== undefined && c.value === typed ? -1000
						: Search.matchScore([[String(c.label), 0], [c.subtitle ?? "", 4], [c.keywords ?? "", 8]], pane.q));
					return ranked.map(c => {
						var active = c.active !== undefined ? !!c.active : c.value === activeVal;
						return {
							label: String(c.label),
							subtitle: c.subtitle ?? "",
							heading: pane.q !== "" ? "" : (c.heading ?? ""),
							icon: c.appIcon ?? "",
							lineIcon: c.lineIcon ? c.lineIcon : active ? "check" : "",
							confirm: c.confirm,
							run: () => {
								pane.pick(c.value);
								return false;
							}
						};
					});
				}
				var isGlobalSearch = pane.filterQuery !== "";
				var all = isGlobalSearch ? Settings.entries
					: pane.section === "changed" ? pane.changedEntries
					: Settings.pageEntries(pane.section);
				var shown = isGlobalSearch ? Search.rank(all, e => pane.score(e)) : all;
				var extrasRows = !isGlobalSearch ? pane.extraRows() : [];
				var links = isGlobalSearch ? Search.rank(pane.actionLinks, l => Search.itemScore(l, pane.filterQuery)) : [];
				return links.concat(extrasRows, shown.map(e => {
					var binding = pane.mode === "bind" && pane.editing?.id === e.id;
					var rv = Settings.rowValue(e);
					if (binding)
						rv = Object.assign({}, rv, { display: "Press key…", changed: true });
					return {
						label: e.label,
						subtitle: isGlobalSearch ? e.group : "",
						desc: e.section === "advanced" ? (e.desc || e.name) : (e.desc ?? ""),
						alwaysDesc: true,
						heading: isGlobalSearch ? "" : pane.section === "changed" ? e.group : e.sub,
						icon: e.appIcon ?? "",
						lineIcon: e.icon,
						armId: e.id,
						entry: e,
						setting: rv,
						run: () => {
							pane.enter(e);
							return false;
						}
					};
				}));
			}

			emptyText: !Settings.loaded ? "Loading settings…" : pane.section === "changed" && pane.filterQuery === "" ? "Nothing changed" : "Nothing matches"
			emptyIcon: !Settings.loaded ? "" : pane.section === "changed" && pane.filterQuery === "" ? "check" : "search"
		}
	}
}
