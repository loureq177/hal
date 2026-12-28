import "../.."
import "../../Search.js" as Search
import QtQuick

// Fixed 2-column cheatsheet of Hyprland binds and shell keys (SUPER + /):
// left category rail previews each group's chords live on the right; typing searches all.
LauncherPane {
	id: pane

	property string section: ""
	property string focusPane: "rail"

	readonly property string q: query.trim()
	readonly property bool showRail: q === "" && railItems.length > 0
	readonly property bool railFocused: showRail && focusPane === "rail"

	icon: "keyboard"
	placeholder: "Search shortcuts…"
	grid: showRail
	canGoBack: q !== "" || focusPane === "list" || Panels.returnTo !== null
	preferredHeight: showRail ? Theme.listHeight : Math.min(Theme.listHeight, list.preferredHeight + layout.footerHeight)

	readonly property var categoryIcons: ({
		"Essential": "zap",
		"Launcher": "search",
		"Windows": "app-window",
		"Special workspaces": "sparkles",
		"System & Tools": "sliders-horizontal",
		"Terminal": "terminal",
		"Session": "lock",
		"Capture": "camera",
		"Notifications": "bell",
		"Media": "volume-2",
		"In the launcher": "keyboard",
		"Mouse": "mouse",
		"Gestures": "hand"
	})

	readonly property var actionIcons: ({
		"Essential: Browser": "globe", "Essential: Terminal": "terminal", "Essential: Launcher": "search",
		"Windows: Focus window": "app-window", "Windows: Move window": "move", "Windows: Resize window": "maximize-2",
		"Windows: Focus previous window": "rotate-ccw", "Windows: Switch to workspace": "layout-grid",
		"Windows: Move window to workspace": "move", "Windows: Close window": "x", "Windows: Kill window": "circle-x",
		"Windows: Toggle fullscreen": "maximize", "Windows: Toggle window split": "columns-2", "Windows: Toggle floating": "copy",
		"Terminal: Scroll": "terminal", "Capture: Screenshot of the screen": "monitor",
		"Notifications: Open latest notification": "message-square", "Notifications: Close latest notification": "x",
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
		if (e.category === "Mouse")
			return "mouse";
		if (e.category === "Gestures")
			return "hand";
		if (e.category === "In the launcher")
			return "search";
		if (e.category === "Special workspaces")
			return e.action === "Agent sandbox" ? "bot" : (Prefs.specials.find(sp => sp.title === e.action)?.icon || "app-window");
		return actionIcons[e.id] ?? Commands.all.find(c => c.bind === e.id)?.icon ?? "keyboard";
	}

	function step(delta: int, repeat: bool): void {
		if (railFocused)
			layout.railView.step(delta, repeat);
		else
			list.step(delta, repeat);
	}

	function stepColumn(delta: int, repeat: bool): void {
		if (repeat || !showRail)
			return;
		if (delta > 0 && railFocused && list.count > 0)
			focusPane = "list";
		else if (delta < 0 && !railFocused)
			focusPane = "rail";
	}

	function tab(delta: int, repeat: bool): void {
		if (showRail) {
			if (!repeat)
				focusPane = focusPane === "rail" ? (list.count > 0 ? "list" : "rail") : "rail";
		} else {
			list.step(delta, repeat);
		}
	}

	function activate(): void {
		if (railFocused && list.count > 0)
			focusPane = "list";
	}

	function back(): bool {
		if (q !== "") {
			pane.queryRequested("");
			return true;
		}
		if (focusPane === "list" && showRail) {
			focusPane = "rail";
			return true;
		}
		return Panels.goBack();
	}

	function home(): bool {
		if (q === "" && focusPane === "rail")
			return false;
		focusPane = "rail";
		if (query !== "")
			pane.queryRequested("");
		return true;
	}

	function opened(params): void {
		section = railItems[0]?.key ?? "";
		focusPane = "rail";
		layout.railView.rewind();
		list.rewind();
	}

	onActiveCategoryChanged: list.rewind()
	onQueryChanged: list.reset()

	RailLayout {
		id: layout
		anchors.fill: parent
		railVisible: pane.showRail
		items: pane.railItems
		activeKey: pane.activeCategory
		railFocused: pane.railFocused
		footerDetail: pane.showRail
			? pane.activeCategory + " · " + list.count + (list.count === 1 ? " shortcut" : " shortcuts")
			: list.count + (list.count === 1 ? " match" : " matches")
		footerHint: pane.railFocused ? "→ / Enter list · ↑↓ categories"
			: pane.showRail ? "← / Esc categories · ↑↓ scroll"
			: "Esc clear search"
		onPicked: key => {
			pane.section = key;
			pane.focusPane = "rail";
		}

		ResultList {
			id: list
			anchors.fill: parent
			focused: !pane.railFocused
			onPointerPicked: {
				if (pane.railFocused)
					pane.focusPane = "list";
			}
			items: {
				var source = pane.showRail
					? Keybinds.entries.filter(e => e.category === pane.activeCategory)
					: Search.rank(Keybinds.entries, e => Search.matchScore([[e.action, 0], [e.chord, 4], [e.category, 7]], pane.q));
				return source.map(e => ({
					label: e.action,
					subtitle: pane.showRail ? "" : e.category,
					heading: "",
					lineIcon: pane.keyIcon(e),
					chord: e.chord,
					run: () => false
				}));
			}
			emptyText: Keybinds.loaded ? "Nothing matches" : "Loading shortcuts…"
			emptyIcon: Keybinds.loaded ? "search" : ""
		}
	}
}
