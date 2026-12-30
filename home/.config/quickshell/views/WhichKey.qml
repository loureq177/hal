import ".."
import "../widgets"
import Quickshell
import Quickshell.Wayland
import QtQuick

// Bottom-left contextual shortcut card: shows live [key, label] pairs for the
// active shell panel, and bare Super + ... desktop chords while Super is held.
PanelWindow {
	id: win

	property var panelHints: []
	property string panelTitle: ""
	readonly property bool inPanel: Panels.active !== "" || Panels.recordOverlayActive
	readonly property bool barBottom: Prefs.values.barPosition === "bottom"

	// Active desktop modifier list in Keybinds.modifiers order (SUPER, CTRL, ALT, SHIFT).
	readonly property var activeMods: {
		var mods = ["SUPER"];
		if (Panels.whichKeyMods & 4)
			mods.push("CTRL");
		if (Panels.whichKeyMods & 8)
			mods.push("ALT");
		if (Panels.whichKeyMods & 1)
			mods.push("SHIFT");
		return mods;
	}

	readonly property string extraModsMeta: {
		var extras = ["Shift", "Ctrl", "Alt"].filter(m =>
			Keybinds.entries.some(e => (e.chord || "").startsWith("SUPER + " + m.toUpperCase() + " + "))
		).map(m => "+" + m);
		return extras.concat(["/ all"]).join(" · ");
	}

	// Live SUPER (+ held modifiers) chords derived dynamically from Hyprland's binds.
	readonly property var desktopHints: {
		if (!Keybinds.loaded)
			return [];
		var prefix = activeMods.join(" + ") + " + ";
		var keyMap = { "H J K L / ← ↓ ↑ →": "HJKL", "SPACE": "Space", "ENTER": "↵", "ESC": "Esc", "TAB": "Tab" };
		var out = [];
		for (const e of Keybinds.entries) {
			var c = e.chord || "";
			if (!c.startsWith(prefix))
				continue;
			var rest = c.slice(prefix.length);
			if (/SHIFT|CTRL|ALT|DRAG|SCROLL/.test(rest))
				continue;
			var act = e.action
				.replace(/^Toggle |^Switch to /, "")
				.replace(/^Focus previous /, "Prev ")
				.replace(/notification center$/i, "Notifications")
				.replace(/latest notification$/i, "notification");
			out.push([keyMap[rest] ?? rest, act.charAt(0).toUpperCase() + act.slice(1)]);
		}
		return out;
	}

	readonly property var liveItems: inPanel ? panelHints : desktopHints
	readonly property bool shown: !Panels.locked && liveItems.length > 0 && (inPanel
		? (Panels.whichKeyHeld || Panels.whichKeyOverride === 1 || (Panels.whichKeyOverride === 0 && Prefs.values.shortcutHints))
		: Panels.whichKeyHeld)
	readonly property var liveSnapshot: ({
		items: liveItems,
		title: inPanel ? (panelTitle || "Shortcuts") : activeMods.map(m => m.charAt(0) + m.slice(1).toLowerCase()).join(" + ") + " +",
		meta: inPanel ? "Super+/" : (activeMods.length > 1 ? "/ all" : extraModsMeta)
	})

	// Latch displayed contents while shown so slide-out never flashes an empty card.
	property var shownItems: []
	property string shownTitle: ""
	property string shownMeta: ""
	property real progress: 0
	property bool drawn: false
	readonly property bool open: !Panels.locked && (shown || progress > 0)
	readonly property bool covered: Hypr.fullscreenOn(Panels.screen)
	readonly property int bottomOffset: win.barBottom ? Theme.panelTop : Theme.panelMargin
	readonly property int shadowPad: 32
	// Match Drawer.qml's overshoot so the exit curve clears the screen edge cleanly.
	readonly property real offscreen: (card.width + Theme.panelMargin) * 1.6

	function syncSnapshot(): void {
		if (!shown)
			return;
		shownItems = liveSnapshot.items;
		shownTitle = liveSnapshot.title;
		shownMeta = liveSnapshot.meta;
	}

	function startSlide(): void {
		slideAnim.stop();
		slideAnim.to = shown ? 1 : 0;
		slideAnim.duration = Theme.animNormal;
		slideAnim.easing.type = shown ? Easing.BezierSpline : Easing.InCubic;
		slideAnim.start();
	}

	onDrawnChanged: {
		if (drawn && shown)
			startSlide();
	}

	onShownChanged: {
		if (shown) {
			screen = Panels.screen;
			syncSnapshot();
			if (!drawn) {
				slideAnim.stop();
				readyFallback.restart();
				return;
			}
		}
		startSlide();
	}
	onOpenChanged: {
		if (!open) {
			drawn = false;
			readyFallback.stop();
			screen = Panels.screen;
		}
	}
	Timer {
		id: readyFallback
		interval: 60
		onTriggered: {
			if (win.open)
				win.drawn = true;
		}
	}
	Connections {
		target: card.Window.window
		enabled: win.open && !win.drawn
		function onFrameSwapped() {
			readyFallback.stop();
			win.drawn = true;
		}
	}
	onLiveSnapshotChanged: syncSnapshot()
	Connections {
		target: Panels
		function onScreenChanged() {
			if (!win.open || !Panels.hasScreen(win.screen))
				win.screen = Panels.screen;
		}
	}

	readonly property int splitAt: shownItems.length > 8 ? Math.ceil(shownItems.length / 2) : shownItems.length
	readonly property int rowFontSize: Theme.fontSizeSmall
	readonly property int headerFontSize: Theme.fontSizeSmall

	function columnKeyWidth(list: var): int {
		if (keyMetrics.font.pixelSize <= 0)
			return 0;
		var w = 0;
		for (const item of list)
			w = Math.max(w, Math.ceil(keyMetrics.advanceWidth(item[0])));
		return w;
	}

	FontMetrics { id: keyMetrics; font.family: Theme.fontMono; font.pixelSize: win.rowFontSize; font.bold: true }
	NumberAnimation {
		id: slideAnim
		target: win
		property: "progress"
		easing.bezierCurve: Theme.easeOutQuint
		onRunningChanged: System.boostGpu("whichkey", running)
	}
	Component.onDestruction: System.boostGpu("whichkey", false)

	// Stay mapped at 1x1 while idle (like StandbyWindow) and size tightly to the card when
	// open so opening panels on multi-GPU external displays avoids a 2nd full-screen surface.
	visible: open || !covered
	color: "transparent"
	exclusionMode: ExclusionMode.Ignore
	exclusiveZone: 0
	mask: Region {}
	WlrLayershell.layer: WlrLayer.Overlay
	WlrLayershell.namespace: "quickshell"
	WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
	screen: Panels.screen
	anchors { bottom: true; left: true }
	implicitWidth: open ? Math.ceil(card.width + Theme.panelMargin + shadowPad) : 1
	implicitHeight: open ? Math.ceil(card.height + bottomOffset + shadowPad) : 1

	component HintColumn: Column {
		id: col
		property var rows: []
		readonly property int keyWidth: win.columnKeyWidth(rows)
		spacing: 5

		Repeater {
			model: col.rows

			delegate: Row {
				required property var modelData
				spacing: 8

				StyledText { width: col.keyWidth; horizontalAlignment: Text.AlignRight; anchors.verticalCenter: parent.verticalCenter; text: modelData[0]; mono: true; font.pixelSize: win.rowFontSize; font.bold: true; color: Theme.accentBlue; textFormat: Text.PlainText }
				StyledText { anchors.verticalCenter: parent.verticalCenter; text: "→"; font.pixelSize: win.rowFontSize; color: Theme.textMuted }
				StyledText { anchors.verticalCenter: parent.verticalCenter; text: modelData[1]; font.pixelSize: win.rowFontSize; color: Theme.textMain; textFormat: Text.PlainText }
			}
		}
	}

	Item {
		id: card
		visible: win.open
		x: Theme.panelMargin - (1 - win.progress) * win.offscreen
		y: win.height - height - win.bottomOffset
		width: contentCol.contentWidth + Theme.paddingCard * 2
		height: contentCol.implicitHeight + Theme.notifPadV * 2

		Squircle { anchors.fill: parent; radius: Theme.roundingElement; color: Theme.surface; borderColor: Theme.border; borderWidth: Theme.borderSize; shadow: true; shadowOffsetY: 8; shadowBlur: 24; shadowOpacity: 0.42 }

		Column {
			id: contentCol
			x: Theme.paddingCard
			y: Theme.notifPadV
			spacing: 8

			readonly property int headerMinWidth: headerLeft.implicitWidth + (win.shownMeta !== "" ? headerMeta.implicitWidth + 18 : 0)
			readonly property int gridWidth: leftCol.implicitWidth + (rightCol.visible ? gridRow.spacing + rightCol.implicitWidth : 0)
			readonly property int contentWidth: Math.max(headerMinWidth, gridWidth)

			Item {
				width: contentCol.contentWidth
				height: Math.max(headerLeft.implicitHeight, headerMeta.implicitHeight)

				Row {
					id: headerLeft
					anchors.left: parent.left
					anchors.verticalCenter: parent.verticalCenter
					spacing: 7
					LineIcon { anchors.verticalCenter: parent.verticalCenter; name: "keyboard"; size: win.headerFontSize; color: Theme.accentBlue }
					StyledText { anchors.verticalCenter: parent.verticalCenter; text: win.shownTitle.toUpperCase(); font.pixelSize: win.headerFontSize; font.bold: true; font.letterSpacing: 0.8; color: Theme.textDim; textFormat: Text.PlainText }
				}

				StyledText { id: headerMeta; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; text: win.shownMeta; mono: true; font.pixelSize: win.headerFontSize; color: Theme.textMuted; textFormat: Text.PlainText }
			}

			Rectangle { width: contentCol.contentWidth; height: 1; color: Theme.tileBorder }

			Row {
				id: gridRow
				spacing: 24
				HintColumn { id: leftCol; rows: win.shownItems.slice(0, win.splitAt) }
				HintColumn { id: rightCol; visible: win.splitAt < win.shownItems.length; rows: win.shownItems.slice(win.splitAt) }
			}
		}
	}
}
