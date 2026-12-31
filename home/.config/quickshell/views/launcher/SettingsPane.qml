import "../.."
import "../../widgets"
import "../../Search.js" as Search
import QtQuick
import QtQuick.Layouts

// Fixed 2-column master-detail Settings: left category rail previews the selected category's
// settings live on the right. Opens in browse mode (bare H/J/K/L or arrows navigate; / searches
// all settings; Esc leaves search back to browse). H / ← returns from column 2 to categories,
// L / → / Enter activates or lights up inline slider adjustment (H/J/K/L, arrows, or exact digits),
// and Ctrl+R resets.
LauncherPane {
	id: pane

	// "browse" the settings, "choose" from choices of `editing`, "type" an exact value / slider adjust,
	// "bind" a Quick App shortcut key, or "arrange" the screens.
	property string mode: "browse"
	property var editing: null
	// True once the user starts manually typing inside `type` mode so ←/→ move the text cursor.
	property bool sliderTyped: false
	// Active monitor tab name when multiple displays are connected.
	property string selectedMonitor: ""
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
	readonly property var liveEditingValue: liveEditing ? liveEditing.value : undefined
	onLiveEditingValueChanged: {
		if (mode === "type" && !sliderTyped && liveEditing)
			syncTypeInput();
	}
	readonly property string activeMonitorName: {
		var mons = Settings.monitors;
		if (mons.length === 0)
			return "";
		if (selectedMonitor !== "" && mons.some(m => m.name === selectedMonitor))
			return selectedMonitor;
		return (mons.find(m => !m.disabled) ?? mons[0]).name;
	}
	readonly property bool showMonitorTabs: (mode === "browse" || mode === "type") && filterQuery === "" && section === "displays" && Settings.monitors.length > 1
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
			return [liveEditing.desc || "", r !== "" ? "Range" + r : ""].filter(t => t !== "").join(" · ");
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

	hintsTitle: ({ arrange: "Settings · Arrange", bind: "Settings · Bind", choose: "Settings · Pick", type: "Settings · Edit" })[mode] ?? "Settings"

	hints: {
		if (!pane.visible)
			return [];
		var reset = current !== null && Settings.changed(current) && mode !== "arrange" && mode !== "bind" && !railFocused ? [["Ctrl+R", "Reset"]] : [];
		if (mode === "arrange")
			return [["HJKL", "Move screen"], ["Tab", "Next screen"], ["↵", "Apply"], ["Esc", "Cancel"]];
		if (mode === "bind")
			return [["A–Z", "Assign shortcut"], ["Esc", "Cancel"]];
		if (mode === "choose") {
			if (searchMode)
				return [["↑↓", "Select"], ["↵", "Pick"], ["Esc", "Browse"]].concat(reset);
			return [["J / K", "Select"], ["↵ / L", "Pick"], ["/", "Filter"], ["H / Esc", "Back"]].concat(reset);
		}
		if (mode === "type") {
			if (Settings.hasSlider(liveEditing))
				return [["HJKL", "Adjust"], ["↵ / Esc", "Done"]].concat(reset);
			return (Settings.canStep(liveEditing) ? [["J / K", "Step value"]] : []).concat([["↵", "Apply"], ["Esc", "Cancel"]], reset);
		}
		if (searchMode) {
			var searchVerb = current?.kind === "bool" ? "Toggle" : "Open";
			var stepHint = current && Settings.canStep(current)
				? (rowFocused ? [["←→", "Adjust"]] : [["↓", "Focus to adjust"]])
				: [];
			return [["↑↓", "Browse"], ["↵", searchVerb]].concat(stepHint, reset, [["Esc", "Browse"]]);
		}
		if (railFocused)
			return [["J / K", "Categories"], ["L / ↵", "Open section"], ["/", "Search"]];
		var out = showRail ? [["H", "Categories"]] : [];
		if (showMonitorTabs)
			out = out.concat([["Tab", "Next display"]]);
		if (!current)
			return (currentRow ? out.concat([["↵", "Open"]]) : out).concat([["/", "Search"]]);
		if (current.kind === "shortcut")
			return out.concat(current.readOnly ? [] : [["↵", "Rebind"]], current.stepCustom ? [["Ctrl+E", "Switch app"]] : [], current.remove ? [["Del×2", "Remove"]] : [], [["/", "Search"]]);
		var verb = current.kind === "bool" ? "Toggle"
			: Settings.hasSlider(current) ? "Adjust"
			: current.kind === "arrange" ? "Arrange"
			: Settings.canStep(current) ? (current.kind === "enum" ? "List" : "Edit")
			: "Edit";
		return out.concat([["J / K", "Navigate"], ["L / ↵", verb]], reset, [["/", "Search"]]);
	}

	icon: mode === "browse" ? "settings" : mode === "arrange" ? "monitor" : mode === "bind" ? "keyboard" : "pencil"
	grid: mode === "arrange" ? true
		: mode === "bind" || mode === "type" ? false
		: !searchMode && q === "" ? true
		: mode === "browse" && rowFocused && Settings.canStep(current)
	searchable: mode === "browse" || mode === "choose"
	editable: mode === "type" || (searchable && searchMode)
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
	canGoBack: mode !== "browse" || searchMode || q !== "" || layout.focusPane === "list" || Panels.returnTo !== null

	function score(e: var): int {
		return Search.settingScore(e, filterQuery, true);
	}

	function selectSection(key: string): void {
		var wasSub = mode !== "browse";
		rowFocused = false;
		searchMode = false;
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

	function selectMonitor(name: string): void {
		if (selectedMonitor === name)
			return;
		selectedMonitor = name;
		removal.reset();
		Settings.clearError();
		list.rewind();
	}

	function cycleMonitor(delta: int): void {
		var mons = Settings.monitors;
		if (mons.length < 2)
			return;
		var cur = mons.findIndex(m => m.name === activeMonitorName);
		var next = ((cur < 0 ? 0 : cur) + delta + mons.length) % mons.length;
		selectMonitor(mons[next].name);
	}

	function stepEditing(delta: int): void {
		var live = liveEditing;
		if (!live || !Settings.canStep(live))
			return;
		sliderTyped = false;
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
		else if (mode !== "type") {
			if (mode === "browse" && q !== "")
				rowFocused = true;
			layout.step(delta, repeat);
		}
	}

	function tab(delta: int, repeat: bool): void {
		if (mode === "arrange")
			arrangement.choose(delta);
		else if (mode === "browse" && !railFocused && showMonitorTabs) {
			if (!repeat)
				cycleMonitor(delta);
		} else if (mode !== "type") {
			if (mode === "browse" && q !== "")
				rowFocused = true;
			layout.tab(delta, repeat);
		}
	}

	function stepColumn(delta: int, repeat: bool): void {
		if (mode === "arrange") {
			arrangement.move(delta, 0);
			return;
		}
		if (mode === "browse" && q !== "" && rowFocused && Settings.canStep(current)) {
			list.keepIndex(() => Settings.step(current, delta));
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
			if ((!Settings.hasSlider(liveEditing) || sliderTyped) && !Settings.commitText(liveEditing, query))
				return;
			leave();
			return;
		}
		if (mode === "browse")
			leaveEmptySearch();
		if (railFocused) {
			layout.focusList();
			return;
		}
		list.activate();
	}

	function back(): bool {
		if (mode === "choose" && searchMode) {
			exitSearch();
		} else if (mode !== "browse") {
			leave();
		} else if (exitSearch()) {
			return true;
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
		if (mode === "browse" && !searchMode && q === "" && layout.focusPane === "rail")
			return false;
		mode = "browse";
		editing = null;
		browseQuery = "";
		searchMode = false;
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
		if (section === "displays" && e.monitorName)
			selectedMonitor = e.monitorName;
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
		if (mode === "type") {
			sliderTyped = false;
			syncTypeInput();
		}
	}

	function editValue(): void {
		if (mode !== "browse" || railFocused || !current || current.readOnly)
			return;
		if (current.kind === "shortcut" && current.stepCustom)
			list.keepIndex(() => Settings.step(current, 1));
		else if (Settings.hasSlider(current) || current.kind === "int" || current.kind === "float" || current.kind === "text" || current.kind === "color")
			enterSubmode("type", current, Settings.inputText(current));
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
		rowFocused = false;
		sliderTyped = false;
		mode = "browse";
		editing = null;
		browseQuery = "";
		returnSection = "";
		searchMode = false;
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
			if (params?.query) {
				searchMode = true;
				pane.queryRequested(String(params.query));
			} else if (query !== "") {
				searchMode = true;
			}
		}
	}

	function closed(): void {
		active = false;
		rowFocused = false;
		sliderTyped = false;
		searchMode = false;
		mode = "browse";
		editing = null;
		browseQuery = "";
		returnSection = "";
		removal.reset();
	}

	function captureKey(event): bool {
		if (mode === "browse" && !searchMode && showMonitorTabs
			&& !(event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier))) {
			if (event.key === Qt.Key_BracketLeft) {
				if (!event.isAutoRepeat)
					cycleMonitor(-1);
				return true;
			}
			if (event.key === Qt.Key_BracketRight) {
				if (!event.isAutoRepeat)
					cycleMonitor(1);
				return true;
			}
		}
		if (mode === "type") {
			if (event.key === Qt.Key_Backspace && query === "")
				return true;
			var ctrl = event.modifiers & Qt.ControlModifier;
			var plain = !(event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier | Qt.ShiftModifier));
			if (Settings.canStep(liveEditing)) {
				if (event.key === Qt.Key_Up || (ctrl && (event.key === Qt.Key_K || event.key === Qt.Key_L))
					|| (!ctrl && (event.key === Qt.Key_Plus || event.key === Qt.Key_Equal))
					|| (plain && (event.key === Qt.Key_K || event.key === Qt.Key_L))
					|| (plain && !sliderTyped && event.key === Qt.Key_Right)) {
					stepEditing(1);
					return true;
				}
				var allowMinusStep = liveEditing.kind === "enum" || liveEditing.min === null || liveEditing.min >= 0;
				if (event.key === Qt.Key_Down || (ctrl && (event.key === Qt.Key_J || event.key === Qt.Key_H))
					|| (!ctrl && allowMinusStep && event.key === Qt.Key_Minus)
					|| (plain && (event.key === Qt.Key_J || event.key === Qt.Key_H))
					|| (plain && !sliderTyped && event.key === Qt.Key_Left)) {
					stepEditing(-1);
					return true;
				}
			}
			if (event.key === Qt.Key_Backspace || event.key === Qt.Key_Delete
				|| event.key === Qt.Key_Home || event.key === Qt.Key_End
				|| (ctrl && (event.key === Qt.Key_V || event.key === Qt.Key_X))
				|| (!ctrl && event.text && event.text.length > 0 && event.key !== Qt.Key_Return && event.key !== Qt.Key_Enter && event.key !== Qt.Key_Escape && event.key !== Qt.Key_Tab))
				sliderTyped = true;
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
		sliderTyped = false;
		searchMode = false;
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
		else if (Settings.hasSlider(e))
			enterSubmode("type", e, Settings.inputText(e));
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
		rowFocused = false;
		sliderTyped = false;
		mode = "browse";
		editing = null;
		browseQuery = "";
		searchMode = restoreQuery !== "";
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
		rowFocused = false;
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

		// Horizontal monitor switcher shown at the top of Displays when 2+ monitors are connected.
		Item {
			id: monitorBar
			visible: pane.showMonitorTabs
			anchors.top: chooseHeader.bottom
			anchors.left: parent.left
			anchors.right: parent.right
			height: visible ? monitorPills.pillHeight + 12 : 0
			opacity: pane.mode === "type" ? 0.6 : 1.0

			Behavior on opacity { NumberAnimation { duration: Theme.animFast } }

			PillBar {
				id: monitorPills
				anchors.left: parent.left
				anchors.right: parent.right
				anchors.top: parent.top
				anchors.topMargin: 2
				anchors.leftMargin: 4
				anchors.rightMargin: 4
				model: Settings.monitorTabs
				activeKey: pane.activeMonitorName
				filled: true
				outlined: true
				interactive: pane.mode === "browse"
				onPicked: (_idx, item) => {
					pane.selectMonitor(item.key);
					if (pane.railFocused)
						layout.focusList();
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
			anchors.top: monitorBar.bottom
			anchors.topMargin: (chooseHeader.visible || monitorBar.visible) ? 4 : 0
			anchors.left: parent.left
			anchors.right: parent.right
			anchors.bottom: parent.bottom
			visible: pane.mode !== "arrange"
			focused: !pane.railFocused
			stackedDesc: pane.mode !== "choose"
			editingId: (pane.mode === "type" || pane.mode === "bind") ? (pane.editing?.id ?? "") : ""
			armedId: removal.armed
			armedText: "Delete again to remove"
			onEditDismissed: pane.leave()
			onCurrentIndexChanged: removal.reset()
			onPointerPicked: {
				pane.leaveEmptySearch();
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
				var isDisplaysPage = !isGlobalSearch && pane.section === "displays";
				var multiMonitor = isDisplaysPage && Settings.monitors.length > 1;
				var all = isGlobalSearch ? Settings.entries
					: pane.section === "changed" ? pane.changedEntries
					: Settings.pageEntries(pane.section);
				if (isDisplaysPage) {
					var activeMon = pane.activeMonitorName;
					var perMonitor = all.filter(e => e.monitorName && (!multiMonitor || e.monitorName === activeMon));
					var shared = all.filter(e => !e.monitorName);
					all = perMonitor.concat(shared);
				}
				var shown = isGlobalSearch ? Search.rank(all, e => pane.score(e)) : all;
				var extrasRows = !isGlobalSearch ? pane.extraRows() : [];
				var links = isGlobalSearch ? Search.rank(pane.actionLinks, l => Search.itemScore(l, pane.filterQuery)) : [];
				return links.concat(extrasRows, shown.map(e => {
					var binding = pane.mode === "bind" && pane.editing?.id === e.id;
					var rv = Settings.rowValue(e);
					if (binding)
						rv = Object.assign({}, rv, { display: "Press key…", changed: true });
					var rowHeading = isGlobalSearch ? ""
						: pane.section === "changed" ? e.group
						: isDisplaysPage ? (!e.monitorName && multiMonitor ? "All displays" : "")
						: e.sub;
					return {
						label: e.label,
						subtitle: isGlobalSearch ? e.group : "",
						desc: e.section === "advanced" ? (e.desc || e.name) : (e.desc ?? ""),
						alwaysDesc: true,
						heading: rowHeading,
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
