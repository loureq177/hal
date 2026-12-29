import ".."
import "../widgets"
import Quickshell
import Quickshell.Wayland
import QtQuick

// Pre-recording overlay: single draggable & resizable camera preview box (with magnetic edge/corner
// snapping), followed by a 3-second countdown right before recording starts.
OverlayPanel {
	id: root

	readonly property var parsed: {
		var s = Modes.recordOverlayReq;
		var mp = /^(?:(\S+)\s+)?place\s+(-?\d+),(-?\d+)\s+(\d+)x(\d+)\s+(-?\d+)$/.exec(s);
		if (mp) {
			return {
				kind: "place",
				token: mp[1] || "",
				x: parseInt(mp[2]),
				y: parseInt(mp[3]),
				w: parseInt(mp[4]),
				h: parseInt(mp[5]),
				safeTop: parseInt(mp[6])
			};
		}
		var md = /^(?:(\S+)\s+)?countdown\s+(-?\d+),(-?\d+)\s+(\d+)x(\d+)\s+(\d+)$/.exec(s);
		if (md) {
			return {
				kind: "countdown",
				token: md[1] || "",
				x: parseInt(md[2]),
				y: parseInt(md[3]),
				w: parseInt(md[4]),
				h: parseInt(md[5]),
				secs: parseInt(md[6])
			};
		}
		return null;
	}

	property var req: null
	property bool active: false
	property int posX: 1000
	property int posY: 1000
	property int camW: 360
	property int camH: 202
	property bool resized: false
	property bool interacting: false
	property int secondsLeft: 3
	property string pendingAnswer: ""

	readonly property bool isPlace: req !== null && req.kind === "place"
	readonly property bool isCountdown: req !== null && req.kind === "countdown"

	readonly property string hintsTitle: root.isPlace ? "Camera placement" : "Recording"
	readonly property var hints: root.isPlace ? [
		{ key: "1–4", label: "Snap corner" },
		{ key: "HJKL", label: "Snap edge" },
		{ key: "0", label: "Reset size" },
		{ key: "↵ / Space", label: "Start" },
		{ key: "Esc", label: "Cancel" }
	] : [
		{ key: "↵ / Space", label: "Start now" },
		{ key: "Esc", label: "Cancel" }
	]
	readonly property int margin: 16
	readonly property int borderPx: Theme.borderSize
	readonly property int minSide: 120
	readonly property int maxSide: 640
	readonly property int snapPx: 20
	readonly property real rx: req && screen ? req.x - screen.x : 0
	readonly property real ry: req && screen ? req.y - screen.y : 0
	readonly property real rw: req ? req.w : 0
	readonly property real rh: req ? req.h : 0
	readonly property real uy: isPlace && screen ? req.safeTop - screen.y : ry
	readonly property real uh: Math.max(1, ry + rh - uy)
	readonly property bool fullMonitor: screen !== null && rx <= 1 && ry <= 1 && rw >= screen.width - 2 && rh >= screen.height - 2

	readonly property int availW: Math.max(64, Math.floor(rw - 2 * margin - 2 * borderPx))
	readonly property int availH: Math.max(64, Math.floor(uh - 2 * margin - 2 * borderPx))
	readonly property int minW: Math.min(minSide, availW)
	readonly property int minH: Math.min(minSide, availH)
	readonly property int maxW: Math.max(minW, Math.min(maxSide, availW, Math.floor(rw * 0.45)))
	readonly property int maxH: Math.max(minH, Math.min(maxSide, availH, Math.floor(uh * 0.45)))

	readonly property int outerW: camW + 2 * borderPx
	readonly property int outerH: camH + 2 * borderPx
	readonly property real spanX: Math.max(0, rw - outerW - 2 * margin)
	readonly property real spanY: Math.max(0, uh - outerH - 2 * margin)
	readonly property real boxX: rx + margin + Math.round(spanX * posX / 1000)
	readonly property real boxY: uy + margin + Math.round(spanY * posY / 1000)

	// Quick-jump corner targets (clicking or pressing 1-4 / arrows snaps the single preview box there).
	readonly property var cornerTargets: [
		{ key: "1", px: 0, py: 0 },
		{ key: "2", px: 1000, py: 0 },
		{ key: "3", px: 0, py: 1000 },
		{ key: "4", px: 1000, py: 1000 }
	]

	function screenFor(r): var {
		if (!r)
			return Panels.screen;
		var cx = r.x + r.w / 2;
		var cy = r.y + r.h / 2;
		var hit = Quickshell.screens.find(s => cx >= s.x && cx < s.x + s.width && cy >= s.y && cy < s.y + s.height);
		return hit ?? Panels.screen;
	}

	// Proportional clamp matching record-screen's clamp_cam_size().
	function clampCam(w: int, h: int): var {
		var cw = Math.max(minW, w);
		var ch = Math.max(minH, h);
		var scale = Math.min(1, maxW / cw, maxH / ch);
		if (scale < 1) {
			cw = Math.max(64, Math.floor(cw * scale));
			ch = Math.max(64, Math.floor(ch * scale));
		}
		return { w: cw, h: ch };
	}

	function snapAxis(val: real, lo: real, hi: real): real {
		var mid = (lo + hi) / 2;
		if (Math.abs(val - lo) <= snapPx)
			return lo;
		if (Math.abs(val - hi) <= snapPx)
			return hi;
		if (Math.abs(val - mid) <= snapPx)
			return mid;
		return Math.max(lo, Math.min(hi, val));
	}

	function toFrac(val: real, lo: real, span: real, fallback: int): int {
		if (span <= 0)
			return fallback;
		return Math.max(0, Math.min(1000, Math.round((val - lo) * 1000 / span)));
	}

	function setCorner(px: int, py: int): void {
		posX = px;
		posY = py;
	}

	function finish(answer: string): void {
		if (!active)
			return;
		countdownTimer.stop();
		interacting = false;
		var payload = req && req.token ? req.token + " " + answer : answer;
		active = false;
		if (progress === 0) {
			pendingAnswer = "";
			Modes.answerRecordOverlay(payload);
		} else {
			pendingAnswer = payload;
		}
	}

	function confirmPlacement(): void {
		var saveW = resized ? camW : Prefs.values.recordCamW;
		var saveH = resized ? camH : Prefs.values.recordCamH;
		Modes.saveRecordCam(posX, posY, saveW, saveH);
		finish("ok " + posX + " " + posY + " " + saveW + " " + saveH);
	}

	function resetShape(): void {
		var c = clampCam(Prefs.defaults.recordCamW, Prefs.defaults.recordCamH);
		camW = c.w;
		camH = c.h;
		resized = true;
	}

	onParsedChanged: {
		if (parsed) {
			req = parsed;
			screen = screenFor(parsed);
			pendingAnswer = "";
			interacting = false;
			if (parsed.kind === "place") {
				posX = Math.max(0, Math.min(1000, Prefs.values.recordCamX ?? 1000));
				posY = Math.max(0, Math.min(1000, Prefs.values.recordCamY ?? 1000));
				var c = clampCam(Prefs.values.recordCamW || 360, Prefs.values.recordCamH || 202);
				camW = c.w;
				camH = c.h;
				resized = false;
				countdownTimer.stop();
			} else {
				secondsLeft = Math.max(1, parsed.secs || 3);
				countdownTimer.restart();
				tickPop.restart();
			}
			active = true;
		} else if (active) {
			countdownTimer.stop();
			active = false;
		}
	}

	function resizeAxis(d: int, startPos: real, startSize: int, delta: real, lo: real, hi: real, minSize: int, maxSize: int): var {
		var border2 = 2 * borderPx;
		if (d > 0) {
			var capPos = Math.min(maxSize, Math.floor(hi - startPos - border2));
			return { pos: startPos, size: Math.max(minSize, Math.min(Math.max(minSize, capPos), Math.round(startSize + delta))) };
		}
		if (d < 0) {
			var farEdge = startPos + startSize + border2;
			var capNeg = Math.min(maxSize, Math.floor(farEdge - lo - border2));
			var nextSize = Math.max(minSize, Math.min(Math.max(minSize, capNeg), Math.round(startSize - delta)));
			return { pos: farEdge - (nextSize + border2), size: nextSize };
		}
		return { pos: startPos, size: startSize };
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
			Modes.answerRecordOverlay(ans);
		}
	}

	shown: active
	closeOnLock: false
	holdPointer: false
	syncScreen: false
	openDuration: Theme.animFast
	WlrLayershell.layer: WlrLayer.Overlay

	// Edge/corner resize grip anchored to the opposite side so resizing feels like a real window.
	component ResizeGrip: MouseArea {
		property int dx: 0
		property int dy: 0
		property point origin: Qt.point(0, 0)
		property real startX: 0
		property real startY: 0
		property int startW: 0
		property int startH: 0

		hoverEnabled: true
		preventStealing: true
		cursorShape: dx !== 0 && dy !== 0
			? (dx * dy > 0 ? Qt.SizeFDiagCursor : Qt.SizeBDiagCursor)
			: dx !== 0 ? Qt.SizeHorCursor : Qt.SizeVerCursor

		onPressed: mouse => {
			origin = mapToItem(root.stage, mouse.x, mouse.y);
			startX = root.boxX;
			startY = root.boxY;
			startW = root.camW;
			startH = root.camH;
			root.interacting = true;
			mouse.accepted = true;
		}
		onPositionChanged: mouse => {
			if (!pressed)
				return;
			var p = mapToItem(root.stage, mouse.x, mouse.y);
			var loX = root.rx + root.margin;
			var loY = root.uy + root.margin;
			var ax = root.resizeAxis(dx, startX, startW, p.x - origin.x, loX, root.rx + root.rw - root.margin, root.minW, root.maxW);
			var ay = root.resizeAxis(dy, startY, startH, p.y - origin.y, loY, root.uy + root.uh - root.margin, root.minH, root.maxH);
			var newSpanX = Math.max(0, root.rw - (ax.size + 2 * root.borderPx) - 2 * root.margin);
			var newSpanY = Math.max(0, root.uh - (ay.size + 2 * root.borderPx) - 2 * root.margin);
			root.camW = ax.size;
			root.camH = ay.size;
			root.posX = root.toFrac(ax.pos, loX, newSpanX, root.posX);
			root.posY = root.toFrac(ay.pos, loY, newSpanY, root.posY);
			root.resized = true;
		}
		onReleased: root.interacting = false
		onCanceled: root.interacting = false
		onDoubleClicked: root.resetShape()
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
		if (event.key === Qt.Key_Escape || event.key === Qt.Key_Q) {
			root.finish("cancel");
			event.accepted = true;
			return;
		}
		if (root.isCountdown) {
			if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter || event.key === Qt.Key_Space) {
				root.finish("go");
				event.accepted = true;
			}
			return;
		}
		if (event.key >= Qt.Key_1 && event.key <= Qt.Key_4) {
			var corner = root.cornerTargets[event.key - Qt.Key_1];
			root.setCorner(corner.px, corner.py);
			event.accepted = true;
			return;
		}
		switch (event.key) {
		case Qt.Key_Return:
		case Qt.Key_Enter:
		case Qt.Key_Space:
			root.confirmPlacement();
			break;
		case Qt.Key_Left:
		case Qt.Key_H:
			root.posX = 0;
			break;
		case Qt.Key_Right:
		case Qt.Key_L:
			root.posX = 1000;
			break;
		case Qt.Key_Up:
		case Qt.Key_K:
			root.posY = 0;
			break;
		case Qt.Key_Down:
		case Qt.Key_J:
			root.posY = 1000;
			break;
		case Qt.Key_0:
			root.resetShape();
			break;
		default:
			return;
		}
		event.accepted = true;
	}

	// Background click: starts immediately in countdown; cancels in place mode.
	MouseArea {
		anchors.fill: parent
		onClicked: root.isCountdown ? root.finish("go") : root.finish("cancel")
	}

	// Translucent scrim outside sub-region recordings (place mode only).
	Repeater {
		model: root.isPlace && !root.fullMonitor ? [
			{ x: 0, y: 0, w: root.fullWidth, h: Math.max(0, root.ry) },
			{ x: 0, y: root.ry + root.rh, w: root.fullWidth, h: Math.max(0, root.fullHeight - (root.ry + root.rh)) },
			{ x: 0, y: root.ry, w: Math.max(0, root.rx), h: root.rh },
			{ x: root.rx + root.rw, y: root.ry, w: Math.max(0, root.fullWidth - (root.rx + root.rw)), h: root.rh }
		] : []

		delegate: Rectangle {
			required property var modelData
			x: modelData.x
			y: modelData.y
			width: modelData.w
			height: modelData.h
			color: Theme.alpha(Theme.scrimColor, 0.45)
		}
	}

		// Recording region outline (only for sub-region recordings, never over the top bar on full monitor).
		Rectangle {
			visible: !root.fullMonitor
			x: root.rx
			y: root.ry
			width: root.rw
			height: root.rh
			color: "transparent"
			border.color: root.isCountdown ? Theme.alpha(Theme.critical, 0.7) : Theme.accentBlue
			border.width: 2
			radius: Theme.roundingSubtle

			MouseArea {
				anchors.fill: parent
				enabled: root.isPlace
			}
		}

		// Subtle corner jump markers (hidden behind the single preview box when it sits in that corner).
		Repeater {
			model: root.cornerTargets

			delegate: Rectangle {
				id: cornerChip

				required property var modelData
				readonly property bool occupied: Math.abs(root.posX - modelData.px) < 120 && Math.abs(root.posY - modelData.py) < 120

				visible: root.isPlace && !occupied
				x: modelData.px === 0 ? root.rx + root.margin : root.rx + root.rw - width - root.margin
				y: modelData.py === 0 ? root.uy + root.margin : root.uy + root.uh - height - root.margin
				width: 30
				height: 30
				radius: Theme.roundingSubtle
				color: chipArea.containsMouse ? Theme.tint(Theme.accentBlue) : Theme.surface
				border.color: chipArea.containsMouse ? Theme.accentBlue : Theme.tileBorderHover
				border.width: 1

				Behavior on color { ColorAnimation { duration: Theme.animFast } }
				Behavior on border.color { ColorAnimation { duration: Theme.animFast } }

				StyledText {
					anchors.centerIn: parent
					text: cornerChip.modelData.key
					font.pixelSize: Theme.fontSizeTiny
					font.bold: chipArea.containsMouse
					color: chipArea.containsMouse ? Theme.accentBlue : Theme.textDim
				}

				MouseArea {
					id: chipArea
					anchors.fill: parent
					anchors.margins: -6
					hoverEnabled: true
					cursorShape: Qt.PointingHandCursor
					onClicked: root.setCorner(cornerChip.modelData.px, cornerChip.modelData.py)
				}
			}
		}

		// Single draggable & freely resizable camera preview matching the live webcam to the pixel.
		Rectangle {
			id: camBox

			visible: root.isPlace
			x: root.boxX
			y: root.boxY
			width: root.outerW
			height: root.outerH
			radius: Theme.roundingWindow
			color: Qt.tint(Theme.surface, Theme.tint(Theme.accentBlue))
			border.color: Theme.accentBlue
			border.width: Math.max(2, root.borderPx)

			Behavior on x {
				enabled: !root.interacting
				NumberAnimation { duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
			}
			Behavior on y {
				enabled: !root.interacting
				NumberAnimation { duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
			}

			Column {
				anchors.centerIn: parent
				spacing: 6

				LineIcon {
					anchors.horizontalCenter: parent.horizontalCenter
					name: "webcam"
					size: Math.min(28, Math.max(18, Math.floor(Math.min(root.camW, root.camH) / 6)))
					color: Theme.accentBlue
				}

				StyledText {
					anchors.horizontalCenter: parent.horizontalCenter
					text: root.camW + " × " + root.camH
					tabular: true
					font.pixelSize: Theme.fontSizeSmall
					font.bold: true
				}
			}

			// Drag anywhere on the body to reposition (magnetically snaps to 16 px edges, corners, and centerlines).
			MouseArea {
				id: moveArea

				property point origin: Qt.point(0, 0)
				property real startX: 0
				property real startY: 0

				anchors.fill: parent
				preventStealing: true
				cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor

				onPressed: mouse => {
					origin = mapToItem(root.stage, mouse.x, mouse.y);
					startX = root.boxX;
					startY = root.boxY;
					root.interacting = true;
					mouse.accepted = true;
				}
				onPositionChanged: mouse => {
					if (!pressed)
						return;
					var p = mapToItem(root.stage, mouse.x, mouse.y);
					var loX = root.rx + root.margin;
					var hiX = loX + root.spanX;
					var loY = root.uy + root.margin;
					var hiY = loY + root.spanY;
					var nx = root.snapAxis(startX + (p.x - origin.x), loX, hiX);
					var ny = root.snapAxis(startY + (p.y - origin.y), loY, hiY);
					root.posX = root.toFrac(nx, loX, root.spanX, root.posX);
					root.posY = root.toFrac(ny, loY, root.spanY, root.posY);
				}
				onReleased: root.interacting = false
				onCanceled: root.interacting = false
				onDoubleClicked: root.confirmPlacement()
			}

			// All 4 edges and 4 corners draggable for width/height/diagonal resize.
			Repeater {
				model: [
					{ dx: -1, dy: 0 }, { dx: 1, dy: 0 }, { dx: 0, dy: -1 }, { dx: 0, dy: 1 },
					{ dx: -1, dy: -1 }, { dx: 1, dy: -1 }, { dx: -1, dy: 1 }, { dx: 1, dy: 1 }
				]

				delegate: ResizeGrip {
					required property var modelData
					readonly property int span: modelData.dx !== 0 && modelData.dy !== 0 ? 22 : 14

					dx: modelData.dx
					dy: modelData.dy
					x: dx < 0 ? 0 : dx > 0 ? camBox.width - span : span
					y: dy < 0 ? 0 : dy > 0 ? camBox.height - span : span
					width: dx !== 0 ? span : Math.max(0, camBox.width - 2 * span)
					height: dy !== 0 ? span : Math.max(0, camBox.height - 2 * span)
				}
			}

			// Visual diagonal grip indicator on the corner facing the center of the screen.
			Rectangle {
				readonly property bool onRight: root.posX < 500
				readonly property bool onBottom: root.posY < 500

				x: onRight ? camBox.width - width - 6 : 6
				y: onBottom ? camBox.height - height - 6 : 6
				width: 20
				height: 20
				radius: 10
				color: Theme.surface
				border.color: Theme.accentBlue
				border.width: 1.5

				LineIcon {
					anchors.centerIn: parent
					name: "maximize-2"
					size: 11
					rotation: (parent.onRight === parent.onBottom) ? 90 : 0
					color: Theme.accentBlue
				}
			}
		}

		// Action bar (flips to top-center if you drag the camera into the bottom-center).
		Rectangle {
			id: actionBar

			readonly property bool avoidBottom: root.posY > 650 && root.posX > 220 && root.posX < 780

			visible: root.isPlace
			x: Math.max(Theme.panelMargin, Math.min(parent.width - width - Theme.panelMargin, root.rx + (root.rw - width) / 2))
			y: avoidBottom
				? Math.max(Theme.panelTop, root.uy + Theme.panelMargin)
				: Math.min(parent.height - height - Theme.panelMargin, root.uy + root.uh - height - Theme.panelMargin)
			width: barRow.implicitWidth + 24
			height: Theme.controlHeight + 12
			radius: height / 2
			color: Theme.surface
			border.color: Theme.border
			border.width: Theme.borderSize

			Behavior on y {
				NumberAnimation { duration: Theme.animFast; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
			}

			MouseArea {
				anchors.fill: parent
			}

			Row {
				id: barRow
				anchors.centerIn: parent
				spacing: 12

				TextButton {
					anchors.verticalCenter: parent.verticalCenter
					primary: true
					implicitHeight: Theme.controlHeight - 2
					radius: height / 2
					icon: "video"
					text: "Start"
					onClicked: root.confirmPlacement()
				}
			}
		}

		// Centered 3-2-1 countdown card.
		Rectangle {
			id: countdownCard

			visible: root.isCountdown
			x: Math.max(Theme.panelMargin, Math.min(parent.width - width - Theme.panelMargin, root.rx + (root.rw - width) / 2))
			y: Math.max(Theme.panelTop, Math.min(parent.height - height - Theme.panelMargin, root.ry + (root.rh - height) / 2))
			width: Math.max(220, countdownCol.implicitWidth + 44)
			height: countdownCol.implicitHeight + 32
			radius: Theme.roundingWindow
			color: Theme.surface
			border.color: Theme.tintBorder(Theme.critical)
			border.width: Theme.borderSize

			Column {
				id: countdownCol
				anchors.centerIn: parent
				spacing: 6

				StyledText {
					id: digit
					anchors.horizontalCenter: parent.horizontalCenter
					text: String(root.secondsLeft)
					tabular: true
					font.pixelSize: 56
					font.bold: true
					color: Theme.critical

					NumberAnimation {
						id: tickPop
						target: digit
						property: "scale"
						from: 1.22
						to: 1.0
						duration: Theme.animFast
						easing.type: Easing.BezierSpline
						easing.bezierCurve: Theme.easeOutQuint
					}
				}
			}
		}
}
