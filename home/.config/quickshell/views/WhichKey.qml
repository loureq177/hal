pragma ComponentBehavior: Bound
import ".."
import "../widgets"
import Quickshell
import Quickshell.Wayland
import QtQuick
import QtQuick.Layouts

// Bottom-left contextual shortcut card: shows calm [key, label] hints for the
// active shell panel (after a brief delay so quick actions never flash), and
// category-grouped Super + ... desktop chords while Super is held.
PanelWindow {
	id: win

	property var panelHints: []
	property string panelTitle: ""
	property int panelBottomOffset: 0
	readonly property bool inPanel: Panels.active !== "" || Panels.recordOverlayActive
	readonly property bool barBottom: Prefs.values.barPosition === "bottom"
	readonly property string excludedDesktopBind: "Essentials: Shortcuts"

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

	readonly property string extraModsMeta: ["Shift", "Ctrl", "Alt"].filter(m =>
		Keybinds.entries.some(e => (e.chord || "").startsWith("SUPER + " + m.toUpperCase() + " + "))
	).map(m => "+" + m).join(" · ")

	// Live SUPER (+ held modifiers) chords grouped by category from Hyprland's binds.
	readonly property var desktopGroups: {
		if (!Keybinds.loaded)
			return [];
		var prefix = activeMods.join(" + ") + " + ";
		var keyMap = { "H J K L / ← ↓ ↑ →": "HJKL", "SPACE": "Space", "ENTER": "↵", "ESC": "Esc", "TAB": "Tab" };
		var byCategory = {};
		var order = [];
		for (const e of Keybinds.entries) {
			if (e.id === excludedDesktopBind)
				continue;
			var c = e.chord || "";
			if (!c.startsWith(prefix))
				continue;
			var rest = c.slice(prefix.length);
			if (/SHIFT|CTRL|ALT|DRAG|SCROLL/.test(rest))
				continue;
			var act = e.action
				.replace(/^Toggle |^Switch to | & wallpaper$/gi, "")
				.replace(/^Focus previous window$/, "Previous")
				.replace(/^Move window to /, "To ").replace(/^window | window$/gi, "")
				.replace(/latest notification$/i, "notif");
			var cat = e.category || "Shortcuts";
			if (!byCategory[cat]) {
				byCategory[cat] = { title: cat, rows: [] };
				order.push(byCategory[cat]);
			}
			byCategory[cat].rows.push([keyMap[rest] ?? rest, act.charAt(0).toUpperCase() + act.slice(1)]);
		}
		return order;
	}

	readonly property var liveGroups: inPanel
		? (panelHints && panelHints.length > 0 ? [{ title: "", rows: panelHints }] : [])
		: desktopGroups

	// Delay passive panel hints briefly so quick muscle-memory panel use never flashes the corner card.
	property bool panelReady: false
	readonly property bool wantPanelAuto: !Panels.locked && inPanel && Prefs.values.shortcutHints && liveGroups.length > 0
	readonly property bool shown: !Panels.locked && liveGroups.length > 0 && (Panels.whichKeyHeld || panelReady)

	readonly property var liveSnapshot: ({
		groups: liveGroups,
		title: inPanel ? (panelTitle || "Shortcuts") : activeMods.map(m => m.charAt(0) + m.slice(1).toLowerCase()).join(" + ") + " +",
		meta: inPanel || activeMods.length > 1 ? "" : extraModsMeta,
		inPanel: inPanel
	})

	// Latch displayed contents while shown so fade-out never flashes an empty card.
	property var shownGroups: []
	property string shownTitle: ""
	property string shownMeta: ""
	property bool shownInPanel: false
	property int shownBottomOffset: 0
	property real progress: 0
	readonly property bool open: !Panels.locked && (shown || progress > 0)
	readonly property bool covered: Hypr.fullscreenOn(Panels.screen)
	readonly property int bottomOffset: win.shownBottomOffset > 0 ? win.shownBottomOffset : (win.barBottom ? Theme.panelTop : Theme.panelMargin)
	readonly property int shadowPad: 24
	readonly property var shownColumns: balanceGroups(shownGroups)
	readonly property int rowFontSize: Theme.fontSizeSmall
	readonly property int keyFontSize: Theme.fontSizeTiny
	readonly property int headerFontSize: Theme.fontSizeTiny

	function groupAccent(title: string): string {
		if (title === "Windows")
			return Theme.accentPurple;
		if (title === "Quick Apps")
			return Theme.accentGreen;
		if (title === "Panels")
			return Theme.warning;
		return Theme.accentBlue;
	}

	function balanceGroups(groups: var): var {
		if (!groups || groups.length === 0)
			return [];
		if (groups.length === 1)
			return [groups];
		var indexed = groups.map((g, i) => ({ group: g, index: i, weight: g.rows.length + 2.4 }));
		indexed.sort((a, b) => b.weight - a.weight || a.index - b.index);
		var cols = [[], []];
		var heights = [0, 0];
		for (const item of indexed) {
			var target = heights[0] <= heights[1] ? 0 : 1;
			cols[target].push(item);
			heights[target] += item.weight;
		}
		cols.forEach(c => c.sort((a, b) => a.index - b.index));
		if (cols[1].length > 0 && (cols[0].length === 0 || cols[1][0].index < cols[0][0].index))
			cols = [cols[1], cols[0]];
		return cols.map(c => c.map(x => x.group));
	}

	function columnKeyWidth(list: var): int {
		if (keyMetrics.font.pixelSize <= 0 || !list)
			return 0;
		var w = 0;
		for (const item of list)
			w = Math.max(w, Math.ceil(Math.max(keyMetrics.advanceWidth(item[0]), keyMetrics.boundingRect(item[0]).width)));
		return w;
	}

	function syncSnapshot(): void {
		if (!shown)
			return;
		shownGroups = liveSnapshot.groups;
		shownTitle = liveSnapshot.title;
		shownMeta = liveSnapshot.meta;
		shownInPanel = liveSnapshot.inPanel;
		shownBottomOffset = panelBottomOffset;
	}

	Timer {
		id: panelDelay
		interval: Math.max(Theme.animNormal + 40, 260)
		onTriggered: win.panelReady = true
	}

	onWantPanelAutoChanged: {
		if (wantPanelAuto) {
			if (!panelReady)
				panelDelay.restart();
		} else {
			panelDelay.stop();
			panelReady = false;
		}
	}

	onShownChanged: {
		if (shown) {
			screen = Panels.screen;
			if (wantPanelAuto) {
				panelDelay.stop();
				panelReady = true;
			}
			syncSnapshot();
		}
		fadeAnim.run(shown ? 1 : 0, shown ? Theme.animFast : Math.min(140, Theme.animFast), shown ? "easeOutQuint" : "inCubic", shown && progress === 0);
	}
	onOpenChanged: {
		if (!open)
			screen = Panels.screen;
	}
	onLiveSnapshotChanged: syncSnapshot()
	Connections {
		target: Panels
		function onScreenChanged() {
			if (!win.open || !Panels.hasScreen(win.screen))
				win.screen = Panels.screen;
		}
	}

	FontMetrics { id: keyMetrics; font.family: Theme.fontMono; font.pixelSize: win.keyFontSize; font.bold: true }
	VsyncAnim {
		id: fadeAnim
		host: card
		target: win
		property: "progress"
		onRunningChanged: System.boostGpu("whichkey", running)
	}
	Component.onDestruction: System.boostGpu("whichkey", false)

	// Stay mapped at 1x1 while idle (like StandbyWindow) and defer shrinking until active
	// panels finish closing so wl_egl_window_resize never stalls a panel's close animation.
	readonly property bool holdSize: open || Panels.windowsShown > 0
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
	implicitWidth: holdSize ? Math.ceil(card.width + Theme.panelMargin + shadowPad) : 1
	implicitHeight: holdSize ? Math.ceil(card.height + bottomOffset + shadowPad) : 1

	component GroupCard: Rectangle {
		id: groupBox

		property string title: ""
		property var rows: []
		readonly property string accent: win.groupAccent(title)
		readonly property int keyWidth: win.columnKeyWidth(rows)
		readonly property int keyPadH: 6
		readonly property int keySlotWidth: keyWidth > 0 ? Math.max(22, keyWidth + keyPadH * 2) : 0
		readonly property int padH: 10
		readonly property int padV: 8

		radius: Theme.roundingSubtle
		color: Theme.raised
		border.color: title !== "" ? Theme.tintBorder(accent) : Theme.tileBorder
		border.width: 1
		implicitWidth: groupCol.implicitWidth + padH * 2
		implicitHeight: groupCol.implicitHeight + padV * 2

		Column {
			id: groupCol
			x: groupBox.padH
			y: groupBox.padV
			spacing: 5

			Row {
				visible: groupBox.title !== ""
				spacing: 6
				bottomPadding: 2

				Rectangle {
					anchors.verticalCenter: parent.verticalCenter
					width: 6
					height: 6
					radius: 3
					color: groupBox.accent
				}

				StyledText {
					anchors.verticalCenter: parent.verticalCenter
					text: groupBox.title.toUpperCase()
					font.pixelSize: win.headerFontSize
					font.bold: true
					font.letterSpacing: 0.7
					color: groupBox.accent
					textFormat: Text.PlainText
				}
			}

			Repeater {
				model: groupBox.rows

				delegate: Row {
					id: hintRow
					required property var modelData
					spacing: 10

					Item {
						width: groupBox.keySlotWidth
						height: keyCap.height
						anchors.verticalCenter: parent.verticalCenter

						Rectangle {
							id: keyCap
							anchors.right: parent.right
							anchors.verticalCenter: parent.verticalCenter
							width: Math.max(22, Math.ceil(keyLabel.implicitWidth) + groupBox.keyPadH * 2)
							height: Math.max(19, keyLabel.implicitHeight + 4)
							radius: Math.min(4, Theme.roundingSubtle)
							color: Theme.tint(groupBox.accent)
							border.color: Theme.tintBorder(groupBox.accent)
							border.width: 1

							StyledText {
								id: keyLabel
								anchors.centerIn: parent
								text: hintRow.modelData[0]
								mono: true
								font.pixelSize: win.keyFontSize
								font.bold: true
								color: groupBox.accent
								textFormat: Text.PlainText
							}
						}
					}

					StyledText {
						anchors.verticalCenter: parent.verticalCenter
						text: hintRow.modelData[1]
						font.pixelSize: win.rowFontSize
						color: Theme.textMain
						textFormat: Text.PlainText
					}
				}
			}
		}
	}

	Item {
		id: card
		readonly property int padH: 12
		readonly property int padV: 10
		visible: win.open
		x: Theme.panelMargin
		y: win.height - height - win.bottomOffset
		width: contentCol.contentWidth + padH * 2
		height: contentCol.implicitHeight + padV * 2
		opacity: win.progress
		transform: Translate { y: (1 - win.progress) * 10 }

		Squircle {
			anchors.fill: parent
			radius: Theme.roundingElement
			color: Theme.surface
			borderColor: Theme.selectionBorder
			borderWidth: Theme.hairline
			shadow: true
			shadowOffsetY: 4
			shadowBlur: 16
			shadowOpacity: 0.22
		}

		Column {
			id: contentCol
			x: card.padH
			y: card.padV
			spacing: 8

			readonly property int headerMinWidth: headerLeft.implicitWidth + (win.shownMeta !== "" ? headerMeta.implicitWidth + 16 : 0)
			readonly property int contentWidth: Math.max(headerMinWidth, gridRow.implicitWidth)

			Item {
				width: contentCol.contentWidth
				height: Math.max(headerLeft.implicitHeight, headerMeta.implicitHeight)

				Row {
					id: headerLeft
					anchors.left: parent.left
					anchors.verticalCenter: parent.verticalCenter
					spacing: 6
					LineIcon { anchors.verticalCenter: parent.verticalCenter; name: "keyboard"; size: win.headerFontSize; color: Theme.accentBlue }
					StyledText { anchors.verticalCenter: parent.verticalCenter; text: win.shownTitle.toUpperCase(); font.pixelSize: win.headerFontSize; font.bold: true; font.letterSpacing: 0.8; color: Theme.textMain; textFormat: Text.PlainText }
				}

				StyledText { id: headerMeta; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; text: win.shownMeta; mono: true; font.pixelSize: win.headerFontSize; color: Theme.textMuted; textFormat: Text.PlainText }
			}

			RowLayout {
				id: gridRow
				width: contentCol.contentWidth
				spacing: 8

				Repeater {
					model: win.shownColumns

					delegate: ColumnLayout {
						id: colLayout
						required property var modelData
						Layout.alignment: Qt.AlignTop
						Layout.fillWidth: true
						spacing: 8

						Repeater {
							model: colLayout.modelData

							delegate: GroupCard {
								required property var modelData
								Layout.fillWidth: true
								title: modelData.title
								rows: modelData.rows
							}
						}
					}
				}
			}
		}
	}
}
