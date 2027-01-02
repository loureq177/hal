import "../.."
import "../../Search.js" as Search
import QtQuick

// Fixed 2-column cheatsheet of Hyprland binds and shell keys (SUPER + /):
// left category rail previews each group's chords live on the right; bare H/J/K/L browse, / searches all.
LauncherPane {
	id: pane

	property string section: ""

	readonly property string q: query.trim()
	readonly property bool showRail: q === "" && railItems.length > 0

	icon: "keyboard"
	placeholder: "Search shortcuts…"
	searchable: true
	editable: searchMode
	grid: showRail && !searchMode
	canGoBack: searchMode || q !== "" || layout.focusPane === "list" || Panels.returnTo !== null
	preferredHeight: showRail ? Theme.listHeight : Math.min(Theme.listHeight, list.preferredHeight + layout.footerHeight)

	readonly property var categoryIcons: ({
		"Essentials": "sparkles",
		"Windows": "app-window",
		"Panels": "sliders-horizontal",
		"Quick Apps": "zap",
		"Capture": "camera",
		"Media": "volume-2"
	})

	readonly property var actionIcons: ({
		"Essentials: Browser": "globe", "Essentials: Terminal": "terminal", "Essentials: Launcher": "search",
		"Essentials: Toggle quick app": "zap", "Essentials: Lock screen": "lock",
		"Windows: Focus window": "app-window", "Windows: Move window": "move", "Windows: Resize window": "maximize-2",
		"Windows: Focus previous window": "rotate-ccw", "Windows: Switch to workspace": "layout-grid",
		"Windows: Move window to workspace": "move", "Windows: Close window": "x", "Windows: Kill window": "circle-x",
		"Windows: Toggle fullscreen": "maximize", "Windows: Toggle window split": "columns-2", "Windows: Toggle floating": "copy",
		"Windows: Previous workspace": "mouse", "Windows: Next workspace": "mouse",
		"Panels: Open latest notification": "message-square", "Panels: Close latest notification": "x",
		"Capture: Screenshot of the screen": "monitor",
		"Media: Volume up": "volume-2", "Media: Volume down": "volume-1",
		"Media: Volume up, fine": "volume-2", "Media: Volume down, fine": "volume-1",
		"Media: Volume mute": "volume-x", "Media: Microphone mute": "mic-off",
		"Media: Brightness up": "sun", "Media: Brightness down": "sun",
		"Media: Brightness up, fine": "sun", "Media: Brightness down, fine": "sun",
		"Media: Next track": "skip-forward", "Media: Pause track": "play", "Media: Previous track": "skip-back"
	})

	readonly property var railItems: {
		var counts = {};
		var order = [];
		for (const e of Keybinds.entries) {
			if (!counts[e.category]) {
				counts[e.category] = 0;
				order.push(e.category);
			}
			counts[e.category]++;
		}
		return order.map(cat => ({
			key: cat,
			label: cat,
			icon: categoryIcons[cat] ?? "keyboard",
			badge: String(counts[cat])
		}));
	}
	readonly property string activeCategory: railItems.some(it => it.key === section) ? section : (railItems[0]?.key ?? "")

	function keyIcon(e: var): string {
		if (e.icon)
			return e.icon;
		if (e.category === "Quick Apps")
			return e.action === "Agent sandbox" ? "bot" : (Prefs.specials.find(sp => sp.title === e.action)?.icon || "app-window");
		return actionIcons[e.id] ?? Commands.all.find(c => c.bind === e.id)?.icon ?? "keyboard";
	}

	function actionFor(e: var): var {
		if (!e?.id || e.id === "Essentials: Shortcuts" || e.id === "Essentials: Launcher")
			return null;
		var cmd = Commands.all.find(c => c.bind === e.id);
		if (cmd)
			return { run: cmd.run, confirm: cmd.confirm };
		if (e.category === "Quick Apps") {
			var sp = Prefs.specials.find(s => s.title === e.action);
			if (sp)
				return { run: () => Hypr.toggleSpecial(sp.name) };
		}
		return null;
	}

	function step(delta: int, repeat: bool): void { layout.step(delta, repeat); }
	function stepColumn(delta: int, repeat: bool): void { layout.stepColumn(delta, repeat); }
	function tab(delta: int, repeat: bool): void { layout.tab(delta, repeat); }
	function activate(): void {
		leaveEmptySearch();
		if (layout.railFocused)
			layout.focusList();
		else
			list.activate();
	}

	function back(): bool {
		if (exitSearch())
			return true;
		return layout.backToRail() || Panels.goBack();
	}

	function home(): bool {
		if (!searchMode && q === "" && layout.focusPane === "rail")
			return false;
		searchMode = false;
		layout.focusRail();
		if (query !== "")
			pane.queryRequested("");
		return true;
	}

	function opened(params): void {
		syncSearchMode(params);
		section = railItems[0]?.key ?? "";
		layout.reset();
	}

	function closed(): void {
		searchMode = false;
	}

	onActiveCategoryChanged: list.rewind()
	onQueryChanged: list.reset()

	RailLayout {
		id: layout
		anchors.fill: parent
		railVisible: pane.showRail
		items: pane.railItems
		activeKey: pane.activeCategory
		listView: list
		footerDetail: pane.showRail
			? pane.activeCategory + " · " + list.count + (list.count === 1 ? " shortcut" : " shortcuts")
			: list.count + (list.count === 1 ? " match" : " matches")
		onPicked: key => {
			pane.section = key;
			pane.searchMode = false;
			layout.focusRail();
		}

		ResultList {
			id: list
			anchors.fill: parent
			focused: !layout.railFocused
			onPointerPicked: {
				pane.leaveEmptySearch();
				if (layout.railFocused)
					layout.focusList();
			}
			items: {
				var source = pane.showRail
					? Keybinds.entries.filter(e => e.category === pane.activeCategory)
					: Search.rank(Keybinds.entries, e => Search.matchScore([[e.action, 0], [e.chord, 4], [e.category, 7]], pane.q));
				return source.map(e => {
					var mapped = pane.actionFor(e);
					return {
						label: e.action,
						subtitle: pane.showRail ? "" : e.category,
						heading: "",
						lineIcon: pane.keyIcon(e),
						chord: e.chord,
						confirm: mapped?.confirm,
						runnable: mapped !== null,
						run: mapped ? mapped.run : () => false
					};
				});
			}
			emptyText: Keybinds.loaded ? "Nothing matches" : "Loading shortcuts…"
			emptyIcon: Keybinds.loaded ? "search" : ""
		}
	}
}
