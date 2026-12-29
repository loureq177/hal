import ".."
import "../widgets"
import Quickshell
import Quickshell.Wayland
import QtQuick
import QtQuick.Layouts

// LazyVim-style bottom-left contextual shortcut card: shows live keys for the
// active shell panel (auto when Prefs.values.shortcutHints is on, or on demand
// via Hold Super / Super+/), and top-level Super + ... chords on desktop hold.
PanelWindow {
	id: win

	property var panelHints: []
	property string panelTitle: ""
	readonly property bool inPanel: Panels.active !== "" || Panels.recordOverlayActive
	readonly property bool barBottom: Prefs.values.barPosition === "bottom"

	// Bare SUPER + <key> chords derived dynamically from Hyprland's live binds.
	readonly property var desktopHints: {
		if (!Keybinds.loaded)
			return [];
		var out = [];
		for (const e of Keybinds.entries) {
			var c = e.chord || "";
			if (!c.startsWith("SUPER + "))
				continue;
			var rest = c.slice(8);
			if (rest.includes("SHIFT") || rest.includes("CTRL") || rest.includes("ALT")
				|| rest.includes("DRAG") || rest.includes("SCROLL"))
				continue;
			var shortKey = rest === "H J K L / ← ↓ ↑ →" ? "HJKL"
				: rest === "SPACE" ? "Space"
				: rest === "ENTER" ? "↵"
				: rest === "ESC" ? "Esc"
				: rest === "TAB" ? "Tab"
				: rest;
			var shortAction = e.action
				.replace(/^Toggle /, "")
				.replace(/^Switch to /, "")
				.replace(/^Focus previous /, "Prev ")
				.replace(/notification center$/i, "Notifications")
				.replace(/latest notification$/i, "notif");
			shortAction = shortAction.charAt(0).toUpperCase() + shortAction.slice(1);
			out.push({ key: shortKey, label: shortAction });
		}
		return out;
	}

	readonly property var liveItems: inPanel ? panelHints : desktopHints
	readonly property bool panelAllowed: Panels.whichKeyHeld
		|| Panels.whichKeyOverride === 1
		|| (Panels.whichKeyOverride === 0 && Prefs.values.shortcutHints)
	readonly property bool shown: !Panels.locked
		&& !Panels.screensaver
		&& liveItems.length > 0
		&& (inPanel ? panelAllowed : Panels.whichKeyHeld)

	// Latch displayed contents while shown so fade-out never flashes an empty card.
	property var shownItems: []
	property string shownTitle: ""
	property string shownMeta: ""
	property real progress: 0

	function syncSnapshot(): void {
		if (!shown)
			return;
		shownItems = liveItems;
		shownTitle = inPanel ? (panelTitle || "Shortcuts") : "Super +";
		shownMeta = inPanel ? "Super+/" : "+Shift specials · / all";
	}

	onShownChanged: {
		if (shown) {
			screen = Panels.screen;
			syncSnapshot();
		}
		fadeAnim.stop();
		fadeAnim.to = shown ? 1 : 0;
		fadeAnim.duration = shown ? Theme.animFast : 120;
		fadeAnim.easing.type = shown ? Easing.BezierSpline : Easing.InCubic;
		fadeAnim.start();
	}
	onLiveItemsChanged: syncSnapshot()
	onPanelTitleChanged: syncSnapshot()
	onInPanelChanged: syncSnapshot()
	Connections {
		target: Panels
		function onScreenChanged() {
			if (!win.shown || !Panels.hasScreen(win.screen))
				win.screen = Panels.screen;
		}
	}

	readonly property bool twoCol: shownItems.length > 8
	readonly property int splitAt: twoCol ? Math.ceil(shownItems.length / 2) : shownItems.length
	readonly property var leftItems: shownItems.slice(0, splitAt)
	readonly property var rightItems: twoCol ? shownItems.slice(splitAt) : []

	function columnKeyWidth(list: var): int {
		var w = 0;
		for (const item of list)
			w = Math.max(w, Math.ceil(keyMetrics.advanceWidth(item.key)));
		return Math.max(20, w);
	}

	FontMetrics {
		id: keyMetrics
		font.family: Theme.fontMono
		font.pixelSize: Theme.fontSizeTiny
		font.bold: true
	}

	NumberAnimation {
		id: fadeAnim
		target: win
		property: "progress"
		easing.bezierCurve: Theme.easeOutQuint
	}

	visible: shown || progress > 0
	color: "transparent"
	exclusionMode: ExclusionMode.Ignore
	exclusiveZone: 0
	mask: Region {}

	WlrLayershell.layer: WlrLayer.Overlay
	WlrLayershell.namespace: "quickshell"
	WlrLayershell.keyboardFocus: WlrKeyboardFocus.None

	screen: Panels.screen

	anchors {
		top: true
		bottom: true
		left: true
		right: true
	}

	component HintColumn: Column {
		id: col
		property var rows: []
		readonly property int keyWidth: win.columnKeyWidth(rows)
		spacing: 4

		Repeater {
			model: col.rows

			delegate: Row {
				required property var modelData
				spacing: 7

				StyledText {
					width: col.keyWidth
					horizontalAlignment: Text.AlignRight
					anchors.verticalCenter: parent.verticalCenter
					text: modelData.key
					mono: true
					font.pixelSize: Theme.fontSizeTiny
					font.bold: true
					color: Theme.accentBlue
					textFormat: Text.PlainText
				}

				StyledText {
					anchors.verticalCenter: parent.verticalCenter
					text: "→"
					font.pixelSize: Theme.fontSizeTiny
					color: Theme.textMuted
					textFormat: Text.PlainText
				}

				StyledText {
					anchors.verticalCenter: parent.verticalCenter
					text: modelData.label
					font.pixelSize: Theme.fontSizeTiny
					color: Theme.textMain
					textFormat: Text.PlainText
				}
			}
		}
	}

	Item {
		id: card
		readonly property int bottomMargin: win.barBottom ? Theme.panelTop : Theme.panelMargin

		x: Theme.panelMargin
		y: parent.height - height - bottomMargin + Math.round((1 - win.progress) * 10)
		width: contentCol.implicitWidth + 24
		height: contentCol.implicitHeight + 20
		opacity: win.progress
		scale: 0.96 + 0.04 * win.progress
		transformOrigin: Item.BottomLeft

		Squircle {
			anchors.fill: parent
			radius: Theme.roundingElement
			color: Theme.surface
			borderColor: Theme.border
			borderWidth: Theme.borderSize
			shadow: true
			shadowOffsetY: 8
			shadowBlur: 24
			shadowOpacity: 0.42
		}

		ColumnLayout {
			id: contentCol
			anchors.centerIn: parent
			spacing: 7

			RowLayout {
				Layout.fillWidth: true
				spacing: 14

				Row {
					spacing: 6

					LineIcon {
						anchors.verticalCenter: parent.verticalCenter
						name: "keyboard"
						size: 12
						color: Theme.accentBlue
					}

					StyledText {
						anchors.verticalCenter: parent.verticalCenter
						text: win.shownTitle.toUpperCase()
						font.pixelSize: Theme.fontSizeTiny
						font.bold: true
						font.letterSpacing: 0.8
						color: Theme.textDim
						textFormat: Text.PlainText
					}
				}

				Item {
					Layout.fillWidth: true
				}

				StyledText {
					visible: win.shownMeta !== ""
					text: win.shownMeta
					mono: true
					font.pixelSize: Theme.fontSizeTiny
					color: Theme.textMuted
					textFormat: Text.PlainText
				}
			}

			Rectangle {
				Layout.fillWidth: true
				Layout.preferredHeight: 1
				color: Theme.tileBorder
			}

			Row {
				spacing: 22

				HintColumn {
					rows: win.leftItems
				}

				HintColumn {
					visible: win.rightItems.length > 0
					rows: win.rightItems
				}
			}
		}
	}
}
