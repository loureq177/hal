pragma ComponentBehavior: Bound
import ".."
import "../widgets"
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import QtQuick

// Pre-recording overlay: corner/drag camera placement with shape & size presets,
// plus a 3-2-1 countdown triggered directly over Quickshell IPC (`recordOverlay`).
OverlayPanel {
	id: root

	property var req: null
	property bool active: false
	property int posX: 1000
	property int posY: 1000
	property int camW: 360
	property int camH: 202
	property int shapeIdx: 0
	property int sizeIdx: 1
	property bool resized: false
	property bool dragging: false
	property int secondsLeft: 3
	property string pendingAnswer: ""

	readonly property bool isPlace: req !== null && req.kind === "place"
	readonly property bool isCountdown: req !== null && req.kind === "countdown"
	readonly property string hintsTitle: isPlace ? "Camera placement" : "Recording"
	readonly property var hints: isPlace
		? [["1–4 / HJKL", "Move"], ["Tab", "Shape"], ["- / +", "Size"], ["0", "Reset"], ["↵ / Space", "Start"], ["Esc", "Cancel"]]
		: [["↵ / Space", "Start now"], ["Esc", "Cancel"]]

	readonly property int margin: 16
	readonly property int borderPx: Theme.borderSize
	readonly property real rx: req && screen ? req.x - screen.x : 0
	readonly property real ry: req && screen ? req.y - screen.y : 0
	readonly property real rw: req ? req.w : 0
	readonly property real rh: req ? req.h : 0
	readonly property real uy: isPlace && screen ? req.extra - screen.y : ry
	readonly property real uh: Math.max(1, ry + rh - uy)
	readonly property bool fullMonitor: screen !== null && rx <= 1 && ry <= 1 && rw >= screen.width - 2 && rh >= screen.height - 2
	readonly property real spanX: Math.max(0, rw - (camW + 2 * borderPx) - 2 * margin)
	readonly property real spanY: Math.max(0, uh - (camH + 2 * borderPx) - 2 * margin)
	readonly property real boxX: rx + margin + Math.round(spanX * posX / 1000)
	readonly property real boxY: uy + margin + Math.round(spanY * posY / 1000)

	readonly property var corners: [
		{ key: "1", px: 0, py: 0 }, { key: "2", px: 1000, py: 0 },
		{ key: "3", px: 0, py: 1000 }, { key: "4", px: 1000, py: 1000 }
	]
	readonly property var shapePresets: [
		{ label: "16:9", sizes: [[240, 135], [360, 202], [480, 270]] },
		{ label: "4:3", sizes: [[240, 180], [360, 270], [480, 360]] },
		{ label: "1:1", sizes: [[180, 180], [260, 260], [340, 340]] }
	]
	readonly property var sizeLabels: ["S", "M", "L"]

	// Proportional clamp matching record-screen's clamp_cam_size().
	function clampCam(w: int, h: int): var {
		var aw = Math.max(64, Math.floor(rw - 2 * margin - 2 * borderPx));
		var ah = Math.max(64, Math.floor(uh - 2 * margin - 2 * borderPx));
		var mw = Math.min(120, aw), mh = Math.min(120, ah);
		var xw = Math.max(mw, Math.min(640, aw, Math.floor(rw * 0.45)));
		var xh = Math.max(mh, Math.min(640, ah, Math.floor(uh * 0.45)));
		var cw = Math.max(mw, w), ch = Math.max(mh, h);
		var s = Math.min(1, xw / cw, xh / ch);
		return s < 1 ? { w: Math.max(64, Math.floor(cw * s)), h: Math.max(64, Math.floor(ch * s)) } : { w: cw, h: ch };
	}

	function applyPreset(sIdx: int, zIdx: int): void {
		shapeIdx = ((sIdx % shapePresets.length) + shapePresets.length) % shapePresets.length;
		sizeIdx = ((zIdx % sizeLabels.length) + sizeLabels.length) % sizeLabels.length;
		var dim = shapePresets[shapeIdx].sizes[sizeIdx];
		var c = clampCam(dim[0], dim[1]);
		camW = c.w;
		camH = c.h;
		resized = true;
	}

	function snapFrac(f: real): int {
		var c = Math.max(0, Math.min(1000, f));
		return c < 40 ? 0 : c > 960 ? 1000 : Math.abs(c - 500) < 40 ? 500 : Math.round(c);
	}

	function finish(answer: string): void {
		if (!active)
			return;
		countdownTimer.stop();
		dragging = false;
		var payload = req && req.token ? req.token + " " + answer : answer;
		active = false;
		if (progress === 0) {
			pendingAnswer = "";
			ansFile.setText(payload + "\n");
		} else {
			pendingAnswer = payload;
		}
	}

	function confirmPlacement(): void {
		var w = resized ? camW : Prefs.values.recordCamW;
		var h = resized ? camH : Prefs.values.recordCamH;
		Modes.saveRecordCam(posX, posY, w, h);
		finish("ok " + posX + " " + posY + " " + w + " " + h);
	}

	onActiveChanged: {
		Panels.recordOverlayActive = active;
		if (active)
			focusStage();
	}
	onProgressChanged: {
		if (progress === 0 && pendingAnswer !== "") {
			var ans = pendingAnswer;
			pendingAnswer = "";
			ansFile.setText(ans + "\n");
		}
	}

	shown: active
	fullscreenSurface: true
	closeOnLock: false
	holdPointer: false
	syncScreen: false
	openDuration: Theme.animFast
	WlrLayershell.layer: WlrLayer.Overlay

	FileView { id: ansFile; path: Prefs.runDir + "/record_overlay_ans"; printErrors: false }

	IpcHandler {
		target: "recordOverlay"

		function open(token: string, request: string): string {
			var m = /^(place|countdown)\s+(-?\d+),(-?\d+)\s+(\d+)x(\d+)\s+(-?\d+)$/.exec(String(request || "").trim());
			if (!m)
				return "invalid";
			var r = { kind: m[1], token: String(token || "").trim(), x: parseInt(m[2], 10), y: parseInt(m[3], 10), w: parseInt(m[4], 10), h: parseInt(m[5], 10), extra: parseInt(m[6], 10) };
			var cx = r.x + r.w / 2, cy = r.y + r.h / 2;
			root.req = r;
			root.screen = Quickshell.screens.find(s => cx >= s.x && cx < s.x + s.width && cy >= s.y && cy < s.y + s.height) ?? Panels.screen;
			root.pendingAnswer = "";
			root.dragging = false;
			if (r.kind === "place") {
				root.posX = Math.max(0, Math.min(1000, Prefs.values.recordCamX ?? 1000));
				root.posY = Math.max(0, Math.min(1000, Prefs.values.recordCamY ?? 1000));
				var c = root.clampCam(Prefs.values.recordCamW || 360, Prefs.values.recordCamH || 202);
				root.camW = c.w;
				root.camH = c.h;
				root.shapeIdx = Math.abs(c.w - c.h) < 20 ? 2 : c.w / c.h < 1.5 ? 1 : 0;
				root.sizeIdx = c.w < 280 ? 0 : c.w > 420 ? 2 : 1;
				root.resized = false;
				countdownTimer.stop();
			} else {
				root.secondsLeft = Math.max(1, r.extra || 3);
				countdownTimer.restart();
				tickPop.restart();
			}
			root.active = true;
			return "ok";
		}

		function status(token: string): string {
			var tok = String(token || "").trim();
			var live = (root.active && root.req !== null && (!tok || root.req.token === tok))
				|| (root.pendingAnswer !== "" && (!tok || root.pendingAnswer.startsWith(tok + " ")));
			return live ? "active" : "idle";
		}

		function close(): void {
			countdownTimer.stop();
			root.pendingAnswer = "";
			root.dragging = false;
			root.active = false;
		}

		function saveCam(x: string, y: string, w: string, h: string): void {
			Modes.saveRecordCam(parseInt(x, 10), parseInt(y, 10), parseInt(w, 10), parseInt(h, 10));
		}
	}

	Timer {
		id: countdownTimer
		interval: 1000
		repeat: true
		onTriggered: {
			if (root.secondsLeft <= 1) {
				root.finish("go");
			} else {
				root.secondsLeft -= 1;
				tickPop.restart();
			}
		}
	}

	onKeyPressed: event => {
		if (event.isAutoRepeat)
			return;
		var key = event.key;
		if (key === Qt.Key_Escape || key === Qt.Key_Q)
			root.finish("cancel");
		else if (root.isCountdown) {
			if (key === Qt.Key_Return || key === Qt.Key_Enter || key === Qt.Key_Space)
				root.finish("go");
			else
				return;
		} else if (key >= Qt.Key_1 && key <= Qt.Key_4) {
			var c = root.corners[key - Qt.Key_1];
			root.posX = c.px;
			root.posY = c.py;
		} else if (key === Qt.Key_Return || key === Qt.Key_Enter || key === Qt.Key_Space)
			root.confirmPlacement();
		else if (key === Qt.Key_Left || key === Qt.Key_H)
			root.posX = 0;
		else if (key === Qt.Key_Right || key === Qt.Key_L)
			root.posX = 1000;
		else if (key === Qt.Key_Up || key === Qt.Key_K)
			root.posY = 0;
		else if (key === Qt.Key_Down || key === Qt.Key_J)
			root.posY = 1000;
		else if (key === Qt.Key_Tab || key === Qt.Key_A)
			root.applyPreset(root.shapeIdx + 1, root.sizeIdx);
		else if (key === Qt.Key_Minus || key === Qt.Key_Underscore)
			root.applyPreset(root.shapeIdx, Math.max(0, root.sizeIdx - 1));
		else if (key === Qt.Key_Plus || key === Qt.Key_Equal)
			root.applyPreset(root.shapeIdx, Math.min(root.sizeLabels.length - 1, root.sizeIdx + 1));
		else if (key === Qt.Key_0)
			root.applyPreset(0, 1);
		else
			return;
		event.accepted = true;
	}

	MouseArea { anchors.fill: parent; onClicked: root.isCountdown ? root.finish("go") : root.finish("cancel") }

	// Recording region outline (sub-region recordings only).
	Rectangle {
		visible: !root.fullMonitor
		x: root.rx; y: root.ry; width: root.rw; height: root.rh
		color: "transparent"
		border.color: root.isCountdown ? Theme.alpha(Theme.critical, 0.7) : Theme.accentBlue
		border.width: 2
		radius: Theme.roundingSubtle
		MouseArea { anchors.fill: parent; enabled: root.isPlace }
	}

	// Quick corner jump targets (hidden behind camBox when occupied).
	Repeater {
		model: root.corners
		delegate: Rectangle {
			id: chip
			required property var modelData
			visible: root.isPlace && (Math.abs(root.posX - modelData.px) >= 120 || Math.abs(root.posY - modelData.py) >= 120)
			x: modelData.px === 0 ? root.rx + root.margin : root.rx + root.rw - width - root.margin
			y: modelData.py === 0 ? root.uy + root.margin : root.uy + root.uh - height - root.margin
			width: 30; height: 30; radius: Theme.roundingSubtle
			color: cornerArea.containsMouse ? Theme.tint(Theme.accentBlue) : Theme.surface
			border.color: cornerArea.containsMouse ? Theme.accentBlue : Theme.tileBorderHover
			border.width: 1

			StyledText { anchors.centerIn: parent; text: chip.modelData.key; font.pixelSize: Theme.fontSizeTiny; font.bold: cornerArea.containsMouse; color: cornerArea.containsMouse ? Theme.accentBlue : Theme.textDim }
			MouseArea {
				id: cornerArea
				anchors.fill: parent; anchors.margins: -6; hoverEnabled: true; cursorShape: Qt.PointingHandCursor
				onClicked: { root.posX = chip.modelData.px; root.posY = chip.modelData.py; }
			}
		}
	}

	// Draggable camera preview box matching the live webcam window to the pixel.
	Rectangle {
		visible: root.isPlace
		x: root.boxX; y: root.boxY; width: root.camW + 2 * root.borderPx; height: root.camH + 2 * root.borderPx
		radius: Theme.roundingWindow
		color: Qt.tint(Theme.surface, Theme.tint(Theme.accentBlue))
		border.color: Theme.accentBlue
		border.width: Math.max(2, root.borderPx)

		Behavior on x { enabled: !root.dragging; NumberAnimation { duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint } }
		Behavior on y { enabled: !root.dragging; NumberAnimation { duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint } }

		Column {
			anchors.centerIn: parent
			spacing: 6
			LineIcon { anchors.horizontalCenter: parent.horizontalCenter; name: "webcam"; size: 22; color: Theme.accentBlue }
			StyledText { anchors.horizontalCenter: parent.horizontalCenter; text: root.camW + " × " + root.camH; tabular: true; font.pixelSize: Theme.fontSizeSmall; font.bold: true }
		}

		MouseArea {
			property point origin: Qt.point(0, 0)
			property real startX: 0
			property real startY: 0
			anchors.fill: parent; preventStealing: true; cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor
			onPressed: mouse => { origin = mapToItem(root.stage, mouse.x, mouse.y); startX = root.boxX; startY = root.boxY; root.dragging = true; mouse.accepted = true; }
			onPositionChanged: mouse => {
				if (!pressed)
					return;
				var p = mapToItem(root.stage, mouse.x, mouse.y);
				if (root.spanX > 0)
					root.posX = root.snapFrac((startX + p.x - origin.x - (root.rx + root.margin)) * 1000 / root.spanX);
				if (root.spanY > 0)
					root.posY = root.snapFrac((startY + p.y - origin.y - (root.uy + root.margin)) * 1000 / root.spanY);
			}
			onReleased: root.dragging = false
			onCanceled: root.dragging = false
			onDoubleClicked: root.confirmPlacement()
		}
	}

	// Compact placement action bar (flips to top-center when camBox sits in bottom-center).
	Rectangle {
		readonly property bool avoidBottom: root.posY > 650 && root.posX > 220 && root.posX < 780
		visible: root.isPlace
		x: Math.max(Theme.panelMargin, Math.min(parent.width - width - Theme.panelMargin, root.rx + (root.rw - width) / 2))
		y: avoidBottom ? Math.max(Theme.panelTop, root.uy + Theme.panelMargin) : Math.min(parent.height - height - Theme.panelMargin, root.uy + root.uh - height - Theme.panelMargin)
		width: barRow.implicitWidth + 20; height: Theme.controlHeight + 10; radius: height / 2
		color: Theme.surface; border.color: Theme.border; border.width: Theme.borderSize

		Behavior on y { NumberAnimation { duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint } }
		MouseArea { anchors.fill: parent }

		Row {
			id: barRow
			anchors.centerIn: parent
			spacing: 6

			TextButton { implicitHeight: Theme.controlHeight - 4; radius: height / 2; text: root.shapePresets[root.shapeIdx].label; key: "Tab"; onClicked: root.applyPreset(root.shapeIdx + 1, root.sizeIdx) }
			TextButton { implicitHeight: Theme.controlHeight - 4; radius: height / 2; text: root.sizeLabels[root.sizeIdx]; key: "+"; onClicked: root.applyPreset(root.shapeIdx, root.sizeIdx + 1) }
			TextButton { implicitHeight: Theme.controlHeight - 4; radius: height / 2; text: "Cancel"; onClicked: root.finish("cancel") }
			TextButton { primary: true; implicitHeight: Theme.controlHeight - 4; radius: height / 2; icon: "video"; text: "Start"; onClicked: root.confirmPlacement() }
		}
	}

	// Centered 3-2-1 countdown card.
	Rectangle {
		visible: root.isCountdown
		x: Math.max(Theme.panelMargin, Math.min(parent.width - width - Theme.panelMargin, root.rx + (root.rw - width) / 2))
		y: Math.max(Theme.panelTop, Math.min(parent.height - height - Theme.panelMargin, root.ry + (root.rh - height) / 2))
		width: Math.max(220, digit.implicitWidth + 44); height: digit.implicitHeight + 32; radius: Theme.roundingWindow
		color: Theme.surface; border.color: Theme.tintBorder(Theme.critical); border.width: Theme.borderSize

		StyledText {
			id: digit
			anchors.centerIn: parent
			text: String(root.secondsLeft); tabular: true; font.pixelSize: 56; font.bold: true; color: Theme.critical
			NumberAnimation { id: tickPop; target: digit; property: "scale"; from: 1.22; to: 1.0; duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
		}
	}
}
