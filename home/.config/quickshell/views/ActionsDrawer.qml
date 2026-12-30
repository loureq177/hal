import ".."
import "../widgets"
import "./actionmenu"
import QtQuick
import QtQuick.Layouts

// Volume, brightness and the switches of the desktop, with a page of their
// own for sound, Network, Bluetooth, Warm light, Focus, recording and Error watcher.
// Pressing E (or clicking Edit) enters inline live edit mode right on the tile grid.
Drawer {
	id: win

	name: "actions"
	// "main", or a subview ("sound", "network", "bluetooth", "nightlight", "focus", "record", "debug").
	property string subView: "main"
	property string prevSubView: "main"
	property bool directSubView: false
	// Inline live edit mode on the Quick Actions tile grid (mouse drag + keyboard reorder).
	property bool editing: false
	property bool editInAvailable: false
	property int editIndex: 0
	property string dragId: ""

	onEditInAvailableChanged: {
		if (dragId !== "")
			return;
		if (editInAvailable)
			mainFlick.contentY = Math.max(0, mainFlick.contentHeight - mainFlick.height);
		else
			mainFlick.contentY = 0;
	}

	readonly property var pages: ({ main: mainPage, sound: soundPage, network: networkPage, wifi: networkPage, bluetooth: btPage, nightlight: nightPage, focus: focusPage, record: recordPage, debug: debugPage })
	tall: subView === "sound"
	contentHeight: (pages[subView] ?? mainPage).implicitHeight

	readonly property var subViewTitles: ({ sound: "Sound", network: "Network", wifi: "Network", bluetooth: "Bluetooth", nightlight: "Warm light", focus: "Focus", record: "Record", debug: "Error watcher" })
	readonly property var subViewHints: ({
		sound: [["HJKL", "Navigate / level"], ["Space / ↵", "Pick or play"], ["S / M", "Mute out / mic"], ["P / N", "Prev / next track"], ["O", "Focus app"]],
		network: [["JK", "Navigate"], ["↵ / Space", "Connect / toggle"], ["W", "Wi-Fi on/off"], ["X", "Forget network"]],
		wifi: [["JK", "Navigate"], ["↵ / Space", "Connect / toggle"], ["W", "Wi-Fi on/off"], ["X", "Forget network"]],
		bluetooth: [["JK", "Navigate"], ["↵ / Space", "Connect / disconnect"], ["B", "Bluetooth on/off"], ["R", "Rename device"], ["X", "Forget device"]],
		nightlight: [["←→", "Warmth strength"], ["Space", "Toggle warm light"]],
		focus: [["JK", "Navigate"], ["↵", "Select"], ["Space", "Toggle"]],
		debug: [["JK", "Navigate"], ["↵ / O", "Open log"], ["Space", "Toggle watcher"], ["C", "Clear log"]]
	})
	readonly property string hintsTitle: editing ? "Actions · Edit" : (subViewTitles[subView] ?? "Actions")
	readonly property var hints: {
		if (!win.shown)
			return [];
		if (editing)
			return [["HJKL", "Move selection"], ["Shift+HJKL", "Reorder tile"], ["↵ / Space", editInAvailable ? "Add tile" : "Remove tile"]]
				.concat(Prefs.changed("quickActions") ? [["R", "Reset default"]] : [], [["Esc / E", "Done"]]);
		if (subView === "main")
			return (navRow < sliders.length
				? [["←→", "Adjust level"]].concat(navRow === 0 ? [["Space", "Mute"]] : [])
				: [["HJKL", "Navigate"], ["Space", "Toggle switch"]]
			).concat([["↵ / O", "Open page"], ["Shift+key", "Quick flip tile"], ["E", "Edit tiles"]]);
		var backHint = [["Esc", win.directSubView ? "Close" : "Back"]];
		if (subView === "record")
			return [["JK", "Navigate"]].concat(Modes.recording ? [] : [["Tab", "Switch target"]],
				[["↵ / Space", "Toggle / confirm"]], backHint);
		return (subViewHints[subView] ?? []).concat(backHint);
	}

	// Available Quick Actions tiles; active subset & order come from Prefs.quickActionIds.
	// Shortcuts avoid H/J/K/L (Vim nav), O (open page), S (sound), D (display), E (edit).
	readonly property var tileCatalog: [
		{
			id: "network", key: "N", title: "Network", page: "network",
			icon: System.wiredUp && !System.wifiUp ? "ethernet-port" : !System.wifi ? "ethernet-port" : !System.wifiUp ? "wifi-off" : System.wifiSignal >= 0 ? System.signalIcon(System.wifiSignal) : "wifi",
			subtitle: System.wiredUp && !System.wifiUp ? "Ethernet" : !System.wifi ? (System.online ? "Ethernet" : "Disconnected") : System.wifiStatus,
			active: System.online || System.wifiOn, tint: Theme.accentBlue,
			toggle: System.wifi ? () => System.toggleWifi() : null
		},
		{
			id: "bluetooth", key: "B", title: "Bluetooth", page: "bluetooth",
			icon: System.btIcon, subtitle: System.btStatus,
			active: System.btEnabled, tint: Theme.accentBlue,
			toggle: () => System.toggleBt()
		},
		{
			id: "nightlight", key: "W", title: "Warm light", page: "nightlight",
			icon: "moon", subtitle: Modes.nightLight ? Modes.nightLightStrength + "%" : "",
			active: Modes.nightLight, tint: Theme.warning,
			toggle: () => Modes.toggleNightLight()
		},
		{
			id: "focus", key: "F", title: "Focus", page: "focus",
			icon: Modes.focus ? "bell-off" : "bell",
			subtitle: Modes.focusUntil > 0 ? "Until " + Modes.clockText(Modes.focusUntil) : !Modes.focus && Modes.sharing ? "Screen shared" : "",
			active: Modes.focus, tint: Theme.warning,
			toggle: () => { Modes.focus = !Modes.focus; }
		},
		{
			id: "awake", key: "A", title: "Keep awake", page: "",
			icon: "coffee", subtitle: Modes.awake ? "Active" : "",
			active: Modes.awake, tint: Theme.accentBlue,
			toggle: () => Commands.run("awake")
		},
		{
			id: "record", key: "R", title: Modes.recording ? "Recording" : "Record", page: "record",
			icon: Modes.recording ? "circle-stop" : "video", subtitle: Modes.recording ? "Active" : "",
			active: Modes.recording, tint: Theme.critical,
			toggle: () => Modes.recording ? Modes.stopRecording() : Modes.startRecording()
		},
		{
			id: "screenshot", key: "P", title: "Screenshot", page: "",
			icon: "camera", subtitle: "",
			active: false, tint: Theme.accentBlue,
			toggle: () => Commands.run("screenshot")
		},
		{
			id: "ocr", key: "T", title: "OCR", page: "",
			icon: "scan-text", subtitle: "",
			active: false, tint: Theme.accentBlue,
			toggle: () => Commands.run("ocr")
		},
		{
			id: "picker", key: "I", title: "Color picker", page: "",
			icon: "pipette", subtitle: "",
			active: false, tint: Theme.accentBlue,
			toggle: () => Commands.run("picker")
		},
		{
			id: "dictation", key: "V", title: "Dictation", page: "",
			icon: "audio-lines", subtitle: Modes.dictation !== "" ? "Listening" : "",
			active: Modes.dictation !== "", tint: Theme.critical,
			toggle: () => Commands.run("dictation")
		},
		{
			id: "debug", key: "G", title: "Error watcher", page: "debug",
			icon: "bug", subtitle: Modes.debugCount > 0 ? Modes.debugCount + " logged" : Modes.debug ? "Watching" : "",
			active: Modes.debug, tint: Modes.debugErrors > 0 ? Theme.critical : Theme.warning,
			toggle: () => Modes.toggleDebug()
		}
	].concat(Modes.batteryCareSupported ? [{
		id: "batterycare", key: "C", title: "Battery care", page: "",
		icon: "battery-medium", subtitle: Modes.batteryCare ? "Limit active" : "",
		active: Modes.batteryCare, tint: Theme.accentGreen,
		toggle: () => Commands.script("battery-care")
	}] : [], Settings.powerProfiles.length > 1 ? [{
		id: "power", key: "M", title: "Power mode", page: "",
		icon: "gauge", subtitle: Settings.powerProfileLabel,
		active: Settings.powerProfile !== "" && Settings.powerProfile !== "balanced",
		tint: Settings.powerProfile === "performance" ? Theme.warning : Theme.accentGreen,
		toggle: () => Settings.cyclePowerProfile()
	}] : [])

	readonly property var tileMap: {
		var byId = {};
		for (const item of tileCatalog)
			byId[item.id] = item;
		return byId;
	}
	// Derive catalogIds from tileMap so tileCatalog -> tileMap -> catalogIds -> activeTileIds
	// stays linear and never exposes an id before tileMap has its entry.
	readonly property var catalogIds: Object.keys(tileMap)
	readonly property var activeTileIds: {
		var avail = {};
		for (const id of catalogIds)
			avail[id] = true;
		var chosen = Prefs.quickActionIds.filter(id => avail[id]);
		return chosen.length > 0 ? chosen : catalogIds.slice(0, 4);
	}
	readonly property var inactiveTileIds: {
		var active = {};
		for (const id of activeTileIds)
			active[id] = true;
		return catalogIds.filter(id => !active[id]);
	}
	readonly property var activeTileSpecs: activeTileIds.map(id => tileMap[id]).filter(Boolean)
	readonly property var inactiveTileSpecs: inactiveTileIds.map(id => tileMap[id]).filter(Boolean)
	// Connectivity cards sit above the sliders in normal view; modes & tools sit below as split bars.
	readonly property var topTileIds: activeTileIds.filter(id => id === "network" || id === "bluetooth")
	readonly property var lowerTileIds: activeTileIds.filter(id => id !== "network" && id !== "bluetooth")
	readonly property int topRows: Math.ceil(topTileIds.length / 2)
	readonly property int tileHeight: Math.max(62, Theme.fontSize * 3 + 20)

	// Keyboard row order matches the visual layout: connectivity -> sliders -> lower split bars.
	property int navRow: 0
	property int navCol: 0
	readonly property var sliders: Brightness.percent >= 0 ? [volRow, briRow] : [volRow]
	readonly property int lowerStart: topRows + sliders.length
	readonly property int rowCount: lowerStart + Math.ceil(lowerTileIds.length / 2)

	function updateQuickActions(mutator): var {
		var ids = activeTileSpecs.map(t => t.id);
		if (mutator(ids) === false || ids.length === 0)
			return null;
		Prefs.set("quickActions", ids.join(","));
		return ids;
	}

	function enterEdit(): void {
		var cur = tileAt(navRow, navCol);
		var curIdx = cur ? activeTileIds.indexOf(cur.tileId) : 0;
		subView = "main";
		editing = true;
		editInAvailable = false;
		editIndex = Math.max(0, Math.min(activeTileSpecs.length - 1, curIdx));
		dragId = "";
		mainPage.forceActiveFocus();
	}

	function exitEdit(): void {
		editing = false;
		dragId = "";
		if (Panels.returnTo) {
			Panels.goBack();
			return;
		}
		mainPage.forceActiveFocus();
	}

	function resetQuickActions(): void {
		if (!Prefs.changed("quickActions"))
			return;
		Prefs.reset("quickActions");
		editInAvailable = false;
		editIndex = Math.min(editIndex, activeTileSpecs.length - 1);
	}

	function handleEditKey(key: int, shifted: bool, dx: int, dy: int): bool {
		if (dx !== 0 || dy !== 0) {
			if (!shifted) {
				stepEditGrid(dx, dy);
			} else if (editInAvailable) {
				var pullSpec = dy < 0 ? inactiveTileSpecs[editIndex] : null;
				if (pullSpec) {
					addAvailableTile(pullSpec.id);
					editInAvailable = false;
					editIndex = Math.max(0, activeTileSpecs.findIndex(t => t.id === pullSpec.id));
				} else {
					stepEditGrid(dx, dy);
				}
			} else if (dy > 0 && Math.floor(editIndex / 2) === Math.floor((activeTileSpecs.length - 1) / 2)) {
				var pushSpec = activeTileSpecs[editIndex];
				if (pushSpec && activeTileSpecs.length > 1) {
					removeActiveTile(pushSpec.id);
					editInAvailable = true;
					editIndex = Math.max(0, inactiveTileSpecs.findIndex(t => t.id === pushSpec.id));
				}
			} else {
				var nextEdit = Math.max(0, Math.min(activeTileSpecs.length - 1, editIndex + (dx !== 0 ? dx : dy * 2)));
				moveActiveTile(editIndex, nextEdit);
				editIndex = nextEdit;
			}
			return true;
		}
		if (key === Qt.Key_Escape || key === Qt.Key_Q || key === Qt.Key_E) {
			exitEdit();
		} else if (key === Qt.Key_R) {
			resetQuickActions();
		} else if (key === Qt.Key_Return || key === Qt.Key_Enter || key === Qt.Key_Space) {
			var spec = (editInAvailable ? inactiveTileSpecs : activeTileSpecs)[editIndex];
			if (spec)
				editInAvailable ? addAvailableTile(spec.id) : removeActiveTile(spec.id);
		} else if ((key === Qt.Key_Delete || key === Qt.Key_Backspace) && !editInAvailable) {
			var delSpec = activeTileSpecs[editIndex];
			if (delSpec)
				removeActiveTile(delSpec.id);
		} else {
			return false;
		}
		return true;
	}

	function removeActiveTile(id: string): void {
		var ids = updateQuickActions(list => {
			var idx = list.indexOf(id);
			if (list.length <= 1 || idx < 0)
				return false;
			list.splice(idx, 1);
		});
		if (ids && !editInAvailable)
			editIndex = Math.max(0, Math.min(ids.length - 1, editIndex));
	}

	function addAvailableTile(id: string): void {
		var remaining = inactiveTileSpecs.length - 1;
		var ids = updateQuickActions(list => {
			if (list.includes(id))
				return false;
			list.push(id);
		});
		if (!ids || !editInAvailable)
			return;
		if (remaining <= 0) {
			editInAvailable = false;
			editIndex = ids.length - 1;
		} else {
			editIndex = Math.max(0, Math.min(remaining - 1, editIndex));
		}
	}

	function insertActiveTile(id: string, toIdx: int): void {
		updateQuickActions(list => {
			if (list.includes(id))
				return false;
			list.splice(Math.max(0, Math.min(list.length, toIdx)), 0, id);
		});
	}

	function moveActiveTile(fromIdx: int, toIdx: int): void {
		updateQuickActions(list => {
			var clamped = Math.max(0, Math.min(list.length - 1, toIdx));
			if (fromIdx < 0 || fromIdx >= list.length || fromIdx === clamped)
				return false;
			list.splice(clamped, 0, list.splice(fromIdx, 1)[0]);
		});
	}

	function stepEditGrid(dx: int, dy: int): void {
		var activeLen = activeTileSpecs.length;
		var availLen = inactiveTileSpecs.length;
		var listLen = editInAvailable ? availLen : activeLen;
		if (listLen === 0)
			return;
		if (dx !== 0) {
			var rowStart = Math.floor(editIndex / 2) * 2;
			var rowCols = Math.min(2, listLen - rowStart);
			if (rowCols > 1)
				editIndex = rowStart + (dx > 0 ? 1 : 0);
			return;
		}
		var col = editIndex % 2;
		var next = editIndex + dy * 2;
		if (next >= 0 && next < listLen) {
			editIndex = next;
		} else if (!editInAvailable && dy > 0 && availLen > 0) {
			editInAvailable = true;
			editIndex = Math.min(col, availLen - 1);
		} else if (editInAvailable && dy < 0 && activeLen > 0) {
			editInAvailable = false;
			var lastRowStart = Math.floor((activeLen - 1) / 2) * 2;
			editIndex = Math.min(activeLen - 1, lastRowStart + col);
		} else if (dy > 0 && next >= listLen && editIndex < listLen - 1) {
			editIndex = listLen - 1;
		}
	}

	function isSliderRow(r: int): bool {
		return r >= topRows && r < lowerStart;
	}

	function tileAt(r: int, c: int): Item {
		if (r >= 0 && r < topRows) {
			var ti = r * 2 + c;
			return ti >= 0 && ti < topRepeater.count ? topRepeater.itemAt(ti) : null;
		}
		if (r >= lowerStart) {
			var li = (r - lowerStart) * 2 + c;
			return li >= 0 && li < lowerRepeater.count ? lowerRepeater.itemAt(li) : null;
		}
		return null;
	}

	function selectTopTile(i: int): void {
		if (i < 0)
			return;
		navRow = Math.floor(i / 2);
		navCol = i % 2;
	}

	function selectLowerTile(i: int): void {
		if (i < 0)
			return;
		navRow = lowerStart + Math.floor(i / 2);
		navCol = i % 2;
	}

	// Sideways: volume moves by 2%, brightness by 5%, tile rows switch column.
	function moveSide(delta: int): void {
		if (isSliderRow(navRow)) {
			if (navRow === topRows)
				Audio.step(2 * delta);
			else
				Brightness.setPercent(Brightness.percent + 5 * delta);
			return;
		}
		var len = navRow < topRows ? topTileIds.length : lowerTileIds.length;
		var rowStart = (navRow < topRows ? navRow : navRow - lowerStart) * 2;
		var rowCols = Math.min(2, len - rowStart);
		navCol = rowCols > 1 ? (delta > 0 ? 1 : 0) : 0;
	}

	onShownChanged: {
		if (!shown) {
			editing = false;
			dragId = "";
			directSubView = false;
		}
	}

	onOpened: mode => {
		var wantEdit = mode === "customize" || mode === "edit";
		var next = wantEdit ? "main" : (pages[mode] ? mode : "main");
		directSubView = next !== "main";
		prevSubView = next;
		subView = next;
		editing = wantEdit;
		editInAvailable = false;
		editIndex = 0;
		dragId = "";
		pageSwap.stop();
		pageLayer.opacity = 1;
		pageShift.x = 0;
		Brightness.read();
		Modes.readNightLight();
		navRow = 0;
		navCol = 0;
		(pages[subView] ?? mainPage).forceActiveFocus();
	}
	onSubViewChanged: {
		if (subView === "main")
			directSubView = false;
		if (Panels.active === "actions")
			Panels.mode = subView === "main" ? (editing ? "customize" : "") : subView;
		if (shown && subView !== prevSubView) {
			pageShiftIn.from = subView === "main" ? -18 : 18;
			pageSwap.restart();
		}
		prevSubView = subView;
		(pages[subView] ?? mainPage).forceActiveFocus();
	}

	ParallelAnimation {
		id: pageSwap
		onRunningChanged: System.boostGpu("actions-page", running)
		NumberAnimation { target: pageLayer; property: "opacity"; from: 0; to: 1; duration: Theme.animFast; easing.type: Easing.OutCubic }
		NumberAnimation { id: pageShiftIn; target: pageShift; property: "x"; from: 18; to: 0; duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
	}

	// Brightness changed here lifts the dim behind until the row loses focus.
	readonly property bool onBrightness: shown && subView === "main" && !editing && isSliderRow(navRow) && sliders[navRow - topRows] === briRow
	onOnBrightnessChanged: Brightness.track("actions", onBrightness)
	Component.onDestruction: {
		Brightness.track("actions", false);
		System.boostGpu("actions-page", false);
	}

	// A reading at the top; with `run`, a switch lit while `active`.
	component Status: Rectangle {
		id: chip
		property string icon: ""
		property int iconSize: 16
		property color iconColor: Theme.textDim
		property string text: ""
		property color textColor: Theme.textMain
		property bool textBold: true
		property bool tabular: false
		property var run: null
		property bool active: false
		property color tone: Theme.accentBlue
		property string key: ""
		property bool ready: false

		implicitWidth: statusRow.implicitWidth + 20 + (key !== "" ? 12 : 0)
		implicitHeight: Theme.controlHeight
		radius: Theme.roundingElement
		color: active ? Theme.tint(tone) : statusArea.containsMouse ? Theme.track : Theme.raised
		border.color: active ? Theme.tintBorder(tone) : Theme.tileBorder
		border.width: Theme.hairline

		Component.onCompleted: ready = true
		onActiveChanged: {
			if (ready && win.shown)
				statusPop.restart();
		}

		Behavior on color { ColorAnimation { duration: Theme.animFast } }
		Behavior on border.color { ColorAnimation { duration: Theme.animFast } }

		Press {
			id: statusPress
			target: chip
			depth: 0.95
		}

		SequentialAnimation {
			id: statusPop
			NumberAnimation { target: chip; property: "scale"; to: 1.05; duration: 90; easing.type: Easing.OutCubic }
			NumberAnimation { target: chip; property: "scale"; to: 1.0; duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
		}

		MouseArea {
			id: statusArea
			anchors.fill: parent
			anchors.topMargin: -5
			anchors.bottomMargin: -5
			enabled: chip.run !== null
			hoverEnabled: true
			cursorShape: Qt.PointingHandCursor
			onPressed: statusPress.restart()
			onClicked: chip.run()
		}

		HotkeyHint {
			anchors.right: parent.right
			anchors.bottom: parent.bottom
			anchors.rightMargin: 6
			anchors.bottomMargin: 2
			key: chip.key
			lit: statusArea.containsMouse
		}

		Row {
			id: statusRow
			x: 10
			anchors.verticalCenter: parent.verticalCenter
			spacing: 7

			LineIcon {
				visible: chip.icon !== ""
				anchors.verticalCenter: parent.verticalCenter
				name: chip.icon
				size: chip.iconSize
				color: chip.iconColor
			}

			StyledText {
				visible: chip.text !== ""
				anchors.verticalCenter: parent.verticalCenter
				text: chip.text
				tabular: chip.tabular
				font.pixelSize: Theme.fontSizeSmall
				font.bold: chip.textBold
				color: chip.textColor
			}
		}
	}

	// Shared tile interior (icon badge + title/subtitle + optional trailing glyph) for active tiles,
	// the available shelf, and the floating drag ghost.
	component TileFace: RowLayout {
		id: face

		property string icon: ""
		property string title: ""
		property string subtitle: ""
		property bool active: false
		property color tint: Theme.accentBlue
		property bool compact: false
		property bool highlighted: false
		property bool badgeInteractive: false
		property bool hasSubmenu: false
		property string trailing: ""
		property color trailingColor: Theme.textDim
		property int trailingShift: 0
		readonly property alias badgeItem: badgeRect
		readonly property alias iconItem: faceIcon
		readonly property bool badgeHovered: badgeInteractive && badgeArea.containsMouse

		signal badgePressed()
		signal badgeClicked()

		anchors.fill: parent
		anchors.leftMargin: 10
		anchors.rightMargin: 10
		spacing: compact ? 8 : 10

		Rectangle {
			id: badgeRect
			Layout.preferredWidth: face.compact ? 28 : 42
			Layout.preferredHeight: face.compact ? 28 : 42
			radius: Theme.roundingSubtle
			color: face.active ? (face.badgeHovered ? Theme.hoverOn(face.tint) : face.tint)
				: face.badgeHovered ? Theme.track : Theme.raisedBg

			Behavior on color { ColorAnimation { duration: Theme.animFast } }

			LineIcon {
				id: faceIcon
				anchors.centerIn: parent
				name: face.icon
				size: face.compact ? 15 : 22
				color: face.active ? Theme.bgMain : (face.badgeHovered || face.highlighted) ? Theme.textMain : Theme.textDim

				Behavior on color { ColorAnimation { duration: Theme.animFast } }
			}

			MouseArea {
				id: badgeArea
				anchors.fill: parent
				enabled: face.badgeInteractive
				hoverEnabled: true
				cursorShape: Qt.PointingHandCursor
				onPressed: face.badgePressed()
				onClicked: face.badgeClicked()
			}
		}

		// Clean surface separation without noisy hairline dividers inside connectivity cards.

		ColumnLayout {
			Layout.fillWidth: true
			spacing: 2

			StyledText {
				Layout.fillWidth: true
				text: face.title
				font.pixelSize: face.compact ? Theme.fontSizeSmall : Theme.fontSize
				font.bold: !face.compact
				color: face.compact ? (face.highlighted ? Theme.textMain : Theme.textDim) : Theme.textMain
				elide: Text.ElideRight
			}

			StyledText {
				visible: face.subtitle !== ""
				Layout.fillWidth: true
				text: face.subtitle
				tabular: true
				font.pixelSize: Theme.fontSizeSmall
				color: Theme.textDim
				elide: Text.ElideRight
			}
		}

		LineIcon {
			visible: face.hasSubmenu
			name: "chevron-right"
			size: 16
			color: face.trailingColor
			transform: Translate {
				x: face.trailingShift
				Behavior on x { NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic } }
			}
		}

		StyledText {
			visible: !face.hasSubmenu && face.trailing !== ""
			text: face.trailing
			font.pixelSize: face.compact ? Theme.fontSizeLarge : Theme.fontSize
			font.bold: true
			color: face.trailingColor
			transform: Translate {
				x: face.trailingShift
				Behavior on x { NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic } }
			}

			Behavior on color { ColorAnimation { duration: Theme.animFast } }
		}
	}

	// A switch, a page, or both: the badge flips the switch, the rest opens the page.
	component Tile: Rectangle {
		id: tile

		property int tileIndex: -1
		property bool inTopRow: false
		property string tileId: ""
		property string key: ""
		property string title: ""
		property string subtitle: ""
		property string icon: ""
		property bool active: false
		property color tint: Theme.accentBlue
		property string page: ""
		property var toggle: null
		readonly property bool switchable: page !== "" && toggle !== null
		readonly property bool selected: win.editing ? (!win.editInAvailable && win.editIndex === tileIndex) : (win.tileAt(win.navRow, win.navCol) === tile)
		readonly property bool beingDragged: win.editing && win.dragId !== "" && win.dragId === tileId
		property bool animReady: false

		function open(): void {
			if (!tilePress.running)
				tilePress.restart();
			if (page !== "")
				win.subView = page;
			else if (toggle)
				toggle();
		}

		function flip(): void {
			if (!tilePress.running)
				tilePress.restart();
			if (toggle)
				toggle();
			else
				open();
		}

		Component.onCompleted: animReady = true
		onActiveChanged: {
			if (!animReady || !win.shown || win.editing)
				return;
			toggleAnim.stop();
			toggleAnim.turningOn = active;
			toggleAnim.start();
		}

		Layout.fillWidth: true
		Layout.preferredWidth: 1
		Layout.preferredHeight: win.tileHeight
		radius: Theme.roundingElement
		clip: true
		color: beingDragged ? Theme.alpha(Theme.accentBlue, 0.08) : active ? Theme.tint(tint) : Theme.raised
		border.color: beingDragged ? Theme.accentBlue : win.editing ? (selected ? Theme.accentBlue : Theme.tileBorderHover) : (active ? Theme.tintBorder(tint) : "transparent")
		border.width: beingDragged || (win.editing && selected) ? Theme.borderSize : (active || win.editing ? Theme.hairline : 0)
		opacity: beingDragged ? 0.35 : 1

		Behavior on color { ColorAnimation { duration: Theme.animFast } }
		Behavior on border.color { ColorAnimation { duration: Theme.animFast } }
		Behavior on opacity { NumberAnimation { duration: Theme.animFast } }

		// Soft tint wave blooming outward from the badge when a tile switches on.
		Rectangle {
			id: toggleWave
			x: 31 - width / 2
			y: tile.height / 2 - height / 2
			width: 96
			height: 96
			radius: 48
			color: tile.tint
			opacity: 0
			scale: 0.35
			visible: opacity > 0.005
		}

		ParallelAnimation {
			id: toggleAnim
			property bool turningOn: true
			SequentialAnimation {
				NumberAnimation { target: tileFace.badgeItem; property: "scale"; from: toggleAnim.turningOn ? 0.86 : 1.0; to: toggleAnim.turningOn ? 1.1 : 0.88; duration: toggleAnim.turningOn ? 110 : 85; easing.type: Easing.OutCubic }
				NumberAnimation { target: tileFace.badgeItem; property: "scale"; to: 1.0; duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
			}
			SequentialAnimation {
				NumberAnimation { target: tileFace.iconItem; property: "scale"; from: toggleAnim.turningOn ? 0.78 : 1.0; to: toggleAnim.turningOn ? 1.14 : 0.86; duration: toggleAnim.turningOn ? 120 : 85; easing.type: Easing.OutCubic }
				NumberAnimation { target: tileFace.iconItem; property: "scale"; to: 1.0; duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
			}
			NumberAnimation { target: toggleWave; property: "scale"; from: 0.35; to: toggleAnim.turningOn ? 2.8 : 0.35; duration: toggleAnim.turningOn ? Theme.animNormal : 0; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
			NumberAnimation { target: toggleWave; property: "opacity"; from: toggleAnim.turningOn ? 0.26 : 0; to: 0; duration: toggleAnim.turningOn ? Theme.animNormal : 0; easing.type: Easing.OutCubic }
		}

		ListHighlight {
			selected: tile.selected && !win.editing
		}

		HoverSelect {
			enabled: !win.editing
			onSelected: if (tile.inTopRow) win.selectTopTile(tile.tileIndex)
		}

		Press {
			id: tilePress
			target: tile
			depth: 0.97
		}

		MouseArea {
			anchors.fill: parent
			enabled: !win.editing
			cursorShape: Qt.PointingHandCursor
			onPressed: tilePress.restart()
			onClicked: {
				if (tile.inTopRow)
					win.selectTopTile(tile.tileIndex);
				tile.open();
			}
		}

		TileFace {
			id: tileFace
			icon: tile.icon
			title: tile.title
			subtitle: tile.subtitle
			active: tile.active
			tint: tile.tint
			highlighted: tile.selected
			badgeInteractive: !win.editing && tile.switchable
			hasSubmenu: !win.editing && tile.page !== ""
			trailing: ""
			trailingColor: tile.selected ? Theme.textMain : Theme.textDim
			trailingShift: tile.selected && !win.editing ? 2 : 0
			onBadgePressed: tilePress.restart()
			onBadgeClicked: {
				if (tile.inTopRow)
					win.selectTopTile(tile.tileIndex);
				tile.flip();
			}
		}

		// Edit mode remove badge on top-right corner (click handled by dragOverlay so dragging never breaks).
		Rectangle {
			visible: win.editing && win.activeTileSpecs.length > 1 && !tile.beingDragged
			anchors.top: parent.top
			anchors.right: parent.right
			anchors.topMargin: 6
			anchors.rightMargin: 6
			width: 20
			height: 20
			radius: 10
			color: tile.selected ? Theme.tint(Theme.critical) : Theme.raisedBg
			border.color: tile.selected ? Theme.tintBorder(Theme.critical) : Theme.tileBorder
			border.width: Theme.hairline

			LineIcon {
				anchors.centerIn: parent
				name: "x"
				size: 11
				color: tile.selected ? Theme.critical : Theme.textDim
			}
		}

		HotkeyHint {
			visible: !win.editing && tile.key !== ""
			anchors.right: parent.right
			anchors.bottom: parent.bottom
			anchors.rightMargin: 10
			anchors.bottomMargin: 6
			key: tile.key
			lit: tile.selected
		}
	}

	// Compact split bar below the sliders: left body toggles directly, right › cap opens the subview.
	component SplitTile: Rectangle {
		id: split

		property int tileIndex: -1
		property string tileId: ""
		property string key: ""
		property string title: ""
		property string subtitle: ""
		property string icon: ""
		property bool active: false
		property color tint: Theme.accentBlue
		property string page: ""
		property var toggle: null
		readonly property bool selected: !win.editing && win.tileAt(win.navRow, win.navCol) === split

		function open(): void {
			if (!splitPress.running)
				splitPress.restart();
			if (page !== "")
				win.subView = page;
			else if (toggle)
				toggle();
		}

		function flip(): void {
			if (!splitPress.running)
				splitPress.restart();
			if (toggle)
				toggle();
			else
				open();
		}

		Layout.fillWidth: true
		Layout.preferredWidth: 1
		Layout.preferredHeight: 40
		radius: Theme.roundingElement
		clip: true
		color: active ? Theme.tint(tint) : Theme.raised
		border.color: active ? Theme.tintBorder(tint) : "transparent"
		border.width: active ? Theme.hairline : 0

		Behavior on color { ColorAnimation { duration: Theme.animFast } }
		Behavior on border.color { ColorAnimation { duration: Theme.animFast } }

		ListHighlight { selected: split.selected }
		HoverSelect { onSelected: win.selectLowerTile(split.tileIndex) }
		Press { id: splitPress; target: split; depth: 0.97 }

		RowLayout {
			anchors.fill: parent
			spacing: 0

			Item {
				Layout.fillWidth: true
				Layout.fillHeight: true

				Rectangle {
					anchors.fill: parent
					color: mainArea.containsMouse ? Theme.alpha(Theme.textMain, 0.05) : "transparent"
				}

				RowLayout {
					anchors.fill: parent
					anchors.leftMargin: 10
					anchors.rightMargin: split.page !== "" ? 6 : 10
					spacing: 7

					LineIcon {
						name: split.icon
						size: 16
						color: split.active ? split.tint : (split.selected ? Theme.textMain : Theme.textDim)
					}

					StyledText {
						Layout.fillWidth: true
						text: split.title
						font.pixelSize: Theme.fontSizeSmall
						font.bold: true
						color: split.active ? split.tint : Theme.textMain
						elide: Text.ElideRight
					}

					StyledText {
						visible: split.subtitle !== ""
						text: split.subtitle
						tabular: true
						font.pixelSize: Math.max(11, Theme.fontSizeSmall - 1)
						color: Theme.textDim
						elide: Text.ElideRight
						Layout.maximumWidth: 64
					}

					HotkeyHint {
						visible: split.key !== ""
						key: split.key
						lit: split.selected
					}
				}

				MouseArea {
					id: mainArea
					anchors.fill: parent
					hoverEnabled: true
					cursorShape: Qt.PointingHandCursor
					onPressed: splitPress.restart()
					onClicked: {
						win.selectLowerTile(split.tileIndex);
						split.flip();
					}
				}
			}

			Rectangle {
				visible: split.page !== ""
				Layout.preferredWidth: 1
				Layout.fillHeight: true
				Layout.topMargin: 7
				Layout.bottomMargin: 7
				color: split.active ? Theme.tintBorder(split.tint) : Theme.tileBorder
			}

			Item {
				visible: split.page !== ""
				Layout.preferredWidth: 32
				Layout.fillHeight: true

				Rectangle {
					anchors.fill: parent
					color: subArea.containsMouse ? Theme.alpha(Theme.textMain, 0.07) : "transparent"
				}

				LineIcon {
					anchors.centerIn: parent
					name: "chevron-right"
					size: 15
					color: subArea.containsMouse || split.selected ? Theme.textMain : Theme.textDim
				}

				MouseArea {
					id: subArea
					anchors.fill: parent
					hoverEnabled: true
					cursorShape: Qt.PointingHandCursor
					onPressed: splitPress.restart()
					onClicked: {
						win.selectLowerTile(split.tileIndex);
						split.open();
					}
				}
			}
		}
	}

	Item {
		id: pageLayer
		anchors.fill: parent
		transform: Translate { id: pageShift }

	FocusScope {
		id: mainPage
		anchors.fill: parent
		implicitHeight: mainCol.implicitHeight
		focus: true
		visible: win.subView === "main"

		onVisibleChanged: {
			if (visible)
				mainFlick.contentY = 0;
		}

		// Normal mode: Enter clicks the tile, Space its badge, O opens its page, E enters live edit.
		// Edit mode: HJKL/Arrows navigate grid + shelf, Shift+HJKL/Arrows reorder live, Space/Enter toggle, R resets, Esc/E done.
		Keys.onPressed: event => {
			var key = event.key;
			var shifted = !!(event.modifiers & Qt.ShiftModifier);
			var dx = (key === Qt.Key_H || key === Qt.Key_Left) ? -1 : (key === Qt.Key_L || key === Qt.Key_Right) ? 1 : 0;
			var dy = (key === Qt.Key_K || key === Qt.Key_Up) ? -1 : (key === Qt.Key_J || key === Qt.Key_Down) ? 1 : 0;
			if (event.isAutoRepeat && dx === 0 && dy === 0)
				return;

			if (win.editing) {
				if (win.handleEditKey(key, shifted, dx, dy))
					event.accepted = true;
				return;
			}

			var tile = win.tileAt(win.navRow, win.navCol);
			if (dy !== 0) {
				win.navRow = Math.max(0, Math.min(win.rowCount - 1, win.navRow + dy));
			} else if (dx !== 0) {
				win.moveSide(dx);
			} else if (key === Qt.Key_Return || key === Qt.Key_Enter || key === Qt.Key_Space) {
				if (win.isSliderRow(win.navRow)) {
					if (win.navRow === win.topRows)
						key === Qt.Key_Space ? Audio.toggleMute() : volRow.pageRequested();
					else if (key !== Qt.Key_Space)
						briRow.pageRequested();
				} else if (tile) {
					key === Qt.Key_Space ? tile.flip() : tile.open();
				}
			} else if (key === Qt.Key_O) {
				if (win.isSliderRow(win.navRow))
					win.sliders[win.navRow - win.topRows].pageRequested();
				else if (tile?.page)
					tile.open();
			} else if (key === Qt.Key_E) {
				win.enterEdit();
			} else {
				var shortcuts = [
					{ ok: true, key: volRow.key, run: () => { win.navRow = win.topRows; shifted ? Audio.toggleMute() : volRow.pageRequested(); } },
					{ ok: briRow.visible, key: briRow.key, run: () => { win.navRow = win.topRows + 1; briRow.pageRequested(); } }
				];
				var hit = shortcuts.find(s => s.ok && key === s.key.charCodeAt(0));
				if (hit) {
					hit.run();
				} else {
					var topIdx = win.topTileIds.findIndex(id => (win.tileMap[id]?.key ?? "") !== "" && key === win.tileMap[id].key.charCodeAt(0));
					if (topIdx >= 0) {
						win.selectTopTile(topIdx);
						var topItem = topRepeater.itemAt(topIdx);
						if (topItem)
							shifted ? topItem.flip() : topItem.open();
					} else {
						var lowIdx = win.lowerTileIds.findIndex(id => (win.tileMap[id]?.key ?? "") !== "" && key === win.tileMap[id].key.charCodeAt(0));
						if (lowIdx < 0)
							return;
						win.selectLowerTile(lowIdx);
						var lowItem = lowerRepeater.itemAt(lowIdx);
						if (lowItem)
							shifted ? lowItem.flip() : lowItem.open();
					}
				}
			}
			event.accepted = true;
		}

		Scrollable {
			id: mainFlick
			anchors.fill: parent
			contentHeight: mainCol.implicitHeight
			interactive: contentHeight > height + 1 && win.dragId === ""

			ColumnLayout {
				id: mainCol
				width: mainFlick.width
				spacing: 10

		// Inline edit header: title, Reset (R), Done (Esc).
		RowLayout {
			visible: win.editing
			Layout.fillWidth: true
			spacing: 8

			StyledText {
				Layout.fillWidth: true
				text: "Edit quick actions"
				font.pixelSize: Theme.fontSizeLarge
				font.bold: true
			}

			Status {
				visible: Prefs.changed("quickActions")
				run: () => win.resetQuickActions()
				key: "R"
				icon: "rotate-ccw"
				iconSize: 14
				text: "Reset"
				textBold: false
			}

			TextButton {
				primary: true
				text: "Done"
				implicitHeight: Theme.controlHeight
				onClicked: win.exitEdit()
			}
		}

		// Connectivity hero cards sit cleanly at the top above the sliders.
		GridLayout {
			visible: !win.editing && win.topTileIds.length > 0
			Layout.fillWidth: true
			columns: 2
			columnSpacing: 8
			rowSpacing: 8

			Repeater {
				id: topRepeater
				model: win.topTileIds

				delegate: Tile {
					required property string modelData
					required property int index
					readonly property var spec: win.tileMap[modelData]
					tileIndex: index
					inTopRow: true
					tileId: modelData
					key: spec?.key ?? ""
					title: spec?.title ?? ""
					icon: spec?.icon ?? ""
					subtitle: spec?.subtitle ?? ""
					active: spec?.active ?? false
					tint: spec?.tint ?? Theme.accentBlue
					page: spec?.page ?? ""
					toggle: spec?.toggle ?? null
				}
			}
		}

		ColumnLayout {
			visible: !win.editing
			Layout.fillWidth: true
			spacing: 6

			SliderRow {
				id: volRow
				pill: true
				title: "Volume"
				current: win.navRow === win.topRows
				icon: Audio.icon
				label: !ready ? "…" : Audio.muted ? "Muted" : Audio.volume + "%"
				ready: Audio.ready
				muted: Audio.muted
				value: Audio.volume
				iconInteractive: true
				wheelStep: 2
				key: "S"
				onSelectRequested: win.navRow = win.topRows
				onIconClicked: Audio.toggleMute()
				onScrubbed: v => Audio.setVolume(v)
				// Devices and the microphone.
				pageName: "Sound"
				onPageRequested: win.subView = "sound"
			}

			SliderRow {
				id: briRow
				pill: true
				title: "Display"
				visible: Brightness.percent >= 0
				current: win.navRow === win.topRows + 1 && visible
				icon: "sun"
				label: Brightness.percent + "%"
				ready: visible
				value: Brightness.percent
				key: "D"
				onSelectRequested: win.navRow = win.topRows + 1
				onScrubbed: v => {
					win.navRow = win.topRows + 1;
					Brightness.setPercent(v);
				}
				pageName: "Display settings"
				onPageRequested: Panels.open("launcher", "settings", { section: "displays", back: { panel: "actions" } })
			}
		}

		// Lower modes & actions render as compact split bars below the sliders.
		GridLayout {
			visible: !win.editing && win.lowerTileIds.length > 0
			Layout.fillWidth: true
			columns: 2
			columnSpacing: 8
			rowSpacing: 8

			Repeater {
				id: lowerRepeater
				model: win.lowerTileIds

				delegate: SplitTile {
					required property string modelData
					required property int index
					readonly property var spec: win.tileMap[modelData]
					tileIndex: index
					tileId: modelData
					key: spec?.key ?? ""
					title: spec?.title ?? ""
					icon: spec?.icon ?? ""
					subtitle: spec?.subtitle ?? ""
					active: spec?.active ?? false
					tint: spec?.tint ?? Theme.accentBlue
					page: spec?.page ?? ""
					toggle: spec?.toggle ?? null
				}
			}
		}

		// Quiet bottom utility row: passive RAM readout and ghost Edit trigger (no header clutter).
		RowLayout {
			visible: !win.editing
			Layout.fillWidth: true
			Layout.topMargin: 2
			spacing: 6

			Row {
				visible: System.memoryPercent >= 0
				spacing: 5
				leftPadding: 4

				LineIcon {
					anchors.verticalCenter: parent.verticalCenter
					name: "memory-stick"
					size: 13
					color: System.memoryPercent >= 90 ? Theme.critical : System.memoryPercent >= 75 ? Theme.warning : Theme.textMuted
				}

				StyledText {
					anchors.verticalCenter: parent.verticalCenter
					text: "RAM " + System.memoryPercent + "%"
					tabular: true
					font.pixelSize: Math.max(11, Theme.fontSizeSmall - 1)
					color: System.memoryPercent >= 90 ? Theme.critical : System.memoryPercent >= 75 ? Theme.warning : Theme.textMuted
				}
			}

			Item { Layout.fillWidth: true }

			Rectangle {
				Layout.preferredHeight: 26
				Layout.preferredWidth: editFootRow.implicitWidth + 12
				radius: Theme.roundingSubtle
				color: editFootArea.containsMouse ? Theme.raised : "transparent"

				Row {
					id: editFootRow
					anchors.centerIn: parent
					spacing: 5

					LineIcon {
						anchors.verticalCenter: parent.verticalCenter
						name: "pencil"
						size: 12
						color: editFootArea.containsMouse ? Theme.textMain : Theme.textMuted
					}

					StyledText {
						anchors.verticalCenter: parent.verticalCenter
						text: "Edit"
						font.pixelSize: Math.max(11, Theme.fontSizeSmall - 1)
						color: editFootArea.containsMouse ? Theme.textMain : Theme.textMuted
					}

					HotkeyHint {
						anchors.verticalCenter: parent.verticalCenter
						key: "E"
						lit: editFootArea.containsMouse
					}
				}

				MouseArea {
					id: editFootArea
					anchors.fill: parent
					hoverEnabled: true
					cursorShape: Qt.PointingHandCursor
					onClicked: win.enterEdit()
				}
			}
		}

		// Live 2-column tile grid and available shelf under one drag-and-drop overlay in edit mode.
		Item {
			id: gridHost
			visible: win.editing
			Layout.fillWidth: true
			implicitHeight: editCol.implicitHeight

			ColumnLayout {
				id: editCol
				anchors.left: parent.left
				anchors.right: parent.right
				spacing: 10
				readonly property bool showAvailableSection: win.editing && (win.inactiveTileSpecs.length > 0 || (win.dragId !== "" && win.activeTileSpecs.length > 1))

				GridLayout {
					id: tileGrid
					Layout.fillWidth: true
					columns: 2
					columnSpacing: 8
					rowSpacing: 8

					Repeater {
						id: tileRepeater
						model: win.activeTileIds

						delegate: Tile {
							required property string modelData
							required property int index
							readonly property var spec: win.tileMap[modelData]
							tileIndex: index
							tileId: modelData
							key: spec?.key ?? ""
							title: spec?.title ?? ""
							icon: spec?.icon ?? ""
							subtitle: spec?.subtitle ?? ""
							active: spec?.active ?? false
							tint: spec?.tint ?? Theme.accentBlue
							page: spec?.page ?? ""
							toggle: spec?.toggle ?? null
						}
					}
				}

				// Available tiles shelf shown directly below the active grid during live edit.
				SectionDivider {
					visible: editCol.showAvailableSection
					Layout.fillWidth: true
					title: "Available"
				}

				Rectangle {
					visible: editCol.showAvailableSection && win.inactiveTileSpecs.length === 0
					Layout.fillWidth: true
					Layout.preferredHeight: 46
					radius: Theme.roundingElement
					color: Theme.alpha(Theme.accentBlue, 0.08)
					border.color: Theme.tileBorderHover
					border.width: Theme.hairline

					StyledText {
						anchors.centerIn: parent
						text: "Drop here to hide"
						font.pixelSize: Theme.fontSizeSmall
						color: Theme.textMuted
					}
				}

				GridLayout {
					id: availGrid
					visible: win.editing && win.inactiveTileSpecs.length > 0
					Layout.fillWidth: true
					columns: 2
					columnSpacing: 8
					rowSpacing: 6

					Repeater {
						model: win.inactiveTileIds

						delegate: Rectangle {
							id: availTile
							required property string modelData
							required property int index
							readonly property var spec: win.tileMap[modelData]
							readonly property bool selected: win.editing && win.editInAvailable && win.editIndex === index

							Layout.fillWidth: true
							Layout.preferredWidth: 1
							Layout.preferredHeight: 46
							radius: Theme.roundingElement
							opacity: win.dragId === availTile.modelData ? 0.25 : 1
							color: availTile.selected ? Theme.hoverBg : Theme.raised
							border.color: availTile.selected ? Theme.accentBlue : Theme.tileBorder
							border.width: availTile.selected ? Theme.borderSize : Theme.hairline

							Behavior on color { ColorAnimation { duration: Theme.animFast } }
							Behavior on opacity { NumberAnimation { duration: Theme.animFast } }

							TileFace {
								compact: true
								icon: availTile.spec?.icon ?? ""
								title: availTile.spec?.title ?? ""
								highlighted: availTile.selected
								trailing: "+"
								trailingColor: availTile.selected ? Theme.accentBlue : Theme.textMuted
							}
						}
					}
				}
			}

			// Drag & remove overlay active only in edit mode so mid-drag model updates never drop the pointer.
			MouseArea {
				id: dragOverlay
				anchors.fill: editCol
				visible: win.editing
				hoverEnabled: true
				z: 10
				cursorShape: win.dragId !== "" ? Qt.ClosedHandCursor : Qt.OpenHandCursor

				property int pressIdx: -1
				property bool pressFromAvailable: false
				property real pressX: 0
				property real pressY: 0
				property real grabOffX: 0
				property real grabOffY: 0
				property bool hitRemove: false
				property var dragSpec: null

				readonly property real cellW: (tileGrid.width - 8) / 2
				readonly property real cellStrideX: cellW + 8
				readonly property real cellStrideY: win.tileHeight + 8
				readonly property real availStrideY: 46 + 6
				// Derived from activeTileSpecs so crossing thresholds update before async GridLayout polish.
				readonly property real activeGridBottom: Math.ceil(win.activeTileSpecs.length / 2) * cellStrideY - 8

				function cellAt(px: real, py: real): int {
					var col = px >= cellStrideX ? 1 : 0;
					var row = Math.max(0, Math.floor(py / cellStrideY));
					return row * 2 + col;
				}

				function hitCell(px: real, py: real): var {
					if (py <= tileGrid.height) {
						var idx = cellAt(px, py);
						if (idx < 0 || idx >= win.activeTileSpecs.length)
							return null;
						return {
							inAvailable: false,
							index: idx,
							spec: win.activeTileSpecs[idx],
							offX: px - (idx % 2) * cellStrideX,
							offY: py - Math.floor(idx / 2) * cellStrideY
						};
					}
					if (!availGrid.visible || py < availGrid.y || py > availGrid.y + availGrid.height)
						return null;
					var aIdx = Math.max(0, Math.floor((py - availGrid.y) / availStrideY)) * 2 + (px >= cellStrideX ? 1 : 0);
					if (aIdx < 0 || aIdx >= win.inactiveTileSpecs.length)
						return null;
					return {
						inAvailable: true,
						index: aIdx,
						spec: win.inactiveTileSpecs[aIdx],
						offX: px - (aIdx % 2) * cellStrideX,
						offY: Math.min(win.tileHeight / 2, Math.max(0, py - (availGrid.y + Math.floor(aIdx / 2) * availStrideY)))
					};
				}

				function isOnRemove(px: real, py: real, idx: int): bool {
					if (win.activeTileSpecs.length <= 1)
						return false;
					var col = idx % 2;
					var row = Math.floor(idx / 2);
					var localX = px - col * cellStrideX;
					var localY = py - row * cellStrideY;
					return localX >= cellW - 30 && localX <= cellW && localY >= 0 && localY <= 30;
				}

				function resetDrag(): void {
					win.dragId = "";
					pressIdx = -1;
					pressFromAvailable = false;
					hitRemove = false;
					dragSpec = null;
				}

				onPressed: mouse => {
					var hit = hitCell(mouse.x, mouse.y);
					if (!hit) {
						resetDrag();
						return;
					}
					win.editInAvailable = hit.inAvailable;
					win.editIndex = hit.index;
					pressIdx = hit.index;
					pressFromAvailable = hit.inAvailable;
					pressX = mouse.x;
					pressY = mouse.y;
					grabOffX = hit.offX;
					grabOffY = hit.offY;
					hitRemove = !hit.inAvailable && isOnRemove(mouse.x, mouse.y, hit.index);
					dragSpec = hit.spec;
					mainPage.forceActiveFocus();
				}

				onPositionChanged: mouse => {
					if (pressIdx < 0) {
						var hover = hitCell(mouse.x, mouse.y);
						if (hover) {
							win.editInAvailable = hover.inAvailable;
							win.editIndex = hover.index;
						}
						return;
					}
					if (hitRemove)
						return;
					if (win.dragId === "" && Math.hypot(mouse.x - pressX, mouse.y - pressY) > 6 && dragSpec) {
						win.dragId = dragSpec.id;
					}
					if (win.dragId === "")
						return;
					dragGhost.x = Math.max(-8, Math.min(gridHost.width - dragGhost.width + 8, mouse.x - grabOffX));
					dragGhost.y = Math.max(-8, Math.min(gridHost.height - dragGhost.height + 8, mouse.y - grabOffY));
					if (pressFromAvailable) {
						if (mouse.y <= activeGridBottom + 8) {
							var insertAt = Math.max(0, Math.min(win.activeTileSpecs.length, cellAt(mouse.x, mouse.y)));
							win.insertActiveTile(dragSpec.id, insertAt);
							pressFromAvailable = false;
							win.editInAvailable = false;
							win.editIndex = insertAt;
						}
						return;
					}
					if (win.activeTileSpecs.length > 1 && mouse.y > activeGridBottom + 16) {
						win.removeActiveTile(dragSpec.id);
						pressFromAvailable = true;
						win.editInAvailable = true;
						win.editIndex = Math.max(0, win.inactiveTileSpecs.findIndex(t => t.id === dragSpec.id));
						return;
					}
					var target = Math.max(0, Math.min(win.activeTileSpecs.length - 1, cellAt(mouse.x, mouse.y)));
					var cur = win.activeTileSpecs.findIndex(t => t.id === win.dragId);
					if (cur >= 0 && target !== cur) {
						win.moveActiveTile(cur, target);
						win.editIndex = target;
					}
				}

				onReleased: mouse => {
					if (pressFromAvailable && win.dragId === "" && dragSpec)
						win.addAvailableTile(dragSpec.id);
					else if (hitRemove && pressIdx >= 0 && dragSpec && isOnRemove(mouse.x, mouse.y, pressIdx))
						win.removeActiveTile(dragSpec.id);
					resetDrag();
				}

				onCanceled: resetDrag()
			}

			// Floating lifted preview card while dragging a tile.
			Rectangle {
				id: dragGhost
				visible: win.editing && win.dragId !== "" && dragOverlay.dragSpec !== null
				z: 20
				width: dragOverlay.cellW
				height: win.tileHeight
				scale: 1.03
				radius: Theme.roundingElement
				color: dragOverlay.dragSpec?.active ? Theme.tint(dragOverlay.dragSpec.tint) : Theme.surface
				border.color: Theme.accentBlue
				border.width: Theme.borderSize
				opacity: 0.96

				TileFace {
					icon: dragOverlay.dragSpec?.icon ?? ""
					title: dragOverlay.dragSpec?.title ?? ""
					active: dragOverlay.dragSpec?.active ?? false
					tint: dragOverlay.dragSpec?.tint ?? Theme.accentBlue
					highlighted: true
				}
			}
		}
			}
		}
	}

	SoundSubView {
		id: soundPage
		anchors.fill: parent
		visible: win.subView === "sound"
		direct: win.directSubView
		onBackRequested: win.subView = "main"
	}

	SubViewPage {
		id: nightPage
		anchors.fill: parent
		visible: win.subView === "nightlight"
		direct: win.directSubView
		title: "Warm light"
		subtitle: "From " + Modes.nightStart + " to " + Modes.dayStart
		enabledState: Modes.nightLight
		tone: Theme.warning
		toggleKey: "W"
		onBackRequested: win.subView = "main"
		onToggleRequested: Modes.toggleNightLight()

		Keys.onPressed: event => {
			var key = event.key;
			if (key === Qt.Key_H || key === Qt.Key_Left) {
				Modes.setNightLightKelvin(Math.min(Modes.nightLightWeakest, Modes.nightLightKelvin + 100));
			} else if (key === Qt.Key_L || key === Qt.Key_Right) {
				Modes.setNightLightKelvin(Math.max(Modes.nightLightStrongest, Modes.nightLightKelvin - 100));
			} else if (key === Qt.Key_Space || key === Qt.Key_W) {
				event.isAutoRepeat || Modes.toggleNightLight();
			} else if (key === Qt.Key_O) {
				event.isAutoRepeat || Panels.open("launcher", "settings", { section: "desktop", back: { panel: "actions", mode: "nightlight" } });
			} else if (!nightPage.handleBackKey(event)) {
				return;
			}
			event.accepted = true;
		}

		SliderRow {
			current: false
			icon: "moon"
			label: Modes.nightLightStrength + "%"
			ready: true
			muted: !Modes.nightLight
			tone: Theme.warning
			value: Modes.nightLightStrength
			iconInteractive: true
			onIconClicked: Modes.toggleNightLight()
			onScrubbed: v => Modes.setNightLightKelvin(Modes.kelvinFor(v))
			pageName: "Warm light schedule"
			onPageRequested: Panels.open("launcher", "settings", { section: "desktop", back: { panel: "actions", mode: "nightlight" } })
		}
	}

	FocusSubView {
		id: focusPage
		anchors.fill: parent
		visible: win.subView === "focus"
		direct: win.directSubView
		onBackRequested: win.subView = "main"
	}

	NetworkSubView {
		id: networkPage
		panelOpen: win.settled
		anchors.fill: parent
		visible: win.subView === "network" || win.subView === "wifi"
		direct: win.directSubView
		onBackRequested: win.subView = "main"
	}

	BluetoothSubView {
		id: btPage
		panelOpen: win.settled
		anchors.fill: parent
		visible: win.subView === "bluetooth"
		direct: win.directSubView
		onBackRequested: win.subView = "main"
	}

	RecordSubView {
		id: recordPage
		anchors.fill: parent
		visible: win.subView === "record"
		direct: win.directSubView
		onBackRequested: win.subView = "main"
	}

	ErrorWatcherSubView {
		id: debugPage
		anchors.fill: parent
		visible: win.subView === "debug"
		direct: win.directSubView
		onBackRequested: win.subView = "main"
	}
	}
}
