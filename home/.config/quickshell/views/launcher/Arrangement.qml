import "../.."
import "../../widgets"
import "../../SettingsModel.js" as M
import QtQuick

// The screens as they stand on the desk, in logical pixels: arrows move the chosen one to the
// next edge or alignment of the others, Tab chooses, a drag snaps to edges. Only a draft
// until Settings.arrange takes it.
Item {
	id: root

	// { name, output, label, x, y, w, h }, the parked panel left out.
	property var draft: []
	property int selected: 0
	property bool dirty: false
	// Active pointer drag: { i, sx, sy, origX, origY, x, y, box } (freezes viewport and keeps x/y declarative).
	property var drag: null

	// The buttons, for the mouse: Enter and Esc for the keys.
	signal applyRequested()
	signal cancelRequested()

	readonly property var box: {
		if (draft.length === 0)
			return { x: 0, y: 0, w: 1, h: 1 };
		var x0 = Math.min(...draft.map(d => d.x)), y0 = Math.min(...draft.map(d => d.y));
		var x1 = Math.max(...draft.map(d => d.x + d.w)), y1 = Math.max(...draft.map(d => d.y + d.h));
		return { x: x0, y: y0, w: x1 - x0, h: y1 - y0 };
	}
	readonly property var viewBox: drag ? drag.box : box
	readonly property real zoom: Math.max(0.01, Math.min((width - 48) / viewBox.w, (height - 72) / viewBox.h))
	readonly property real originX: (width - viewBox.w * zoom) / 2 - viewBox.x * zoom
	readonly property real originY: (height - 24 - viewBox.h * zoom) / 2 - viewBox.y * zoom
	// A screen touching none of the others: the pointer could not reach it.
	readonly property bool apart: M.apart(draft)

	function load(): void {
		var list = Settings.monitors.filter(m => M.isActiveMonitor(m)).map(m => {
			var turned = m.transform % 2 === 1;
			return {
				name: m.name,
				output: M.displayOutput(m),
				label: M.displayName(m),
				x: m.x,
				y: m.y,
				w: Math.round((turned ? m.height : m.width) / m.scale),
				h: Math.round((turned ? m.width : m.height) / m.scale),
				focused: m.focused
			};
		});
		draft = list;
		selected = Math.max(0, list.findIndex(d => d.focused));
		drag = null;
		dirty = false;
	}

	function place(i: int, x: int, y: int): bool {
		var committed = M.commitDrag(draft, i, x, y);
		if (!committed)
			return false;
		draft = committed;
		dirty = true;
		return true;
	}

	// The next place along one axis: beside another screen, or level with its edges.
	function move(dx: int, dy: int): void {
		var stop = M.moveStop(draft, selected, dx, dy);
		if (stop)
			place(selected, stop.x, stop.y);
	}

	function choose(delta: int): void {
		if (draft.length > 0)
			selected = (selected + delta + draft.length) % draft.length;
	}

	// Within this many screen pixels a dragged edge meets another's.
	readonly property int snap: 14
	readonly property int dragThresholdPx: 4

	function snapped(i: int, x: real, y: real): var {
		return M.snapped(draft, i, x, y, snap / zoom);
	}

	function places(): var {
		return M.normalizePlaces(draft);
	}

	Repeater {
		model: root.draft

		delegate: Rectangle {
			id: screen
			required property var modelData
			required property int index
			readonly property bool chosen: index === root.selected
			readonly property bool dragging: root.drag !== null && root.drag.i === index
			readonly property int logicalX: dragging ? root.drag.x : modelData.x
			readonly property int logicalY: dragging ? root.drag.y : modelData.y

			x: root.originX + logicalX * root.zoom
			y: root.originY + logicalY * root.zoom
			width: modelData.w * root.zoom
			height: modelData.h * root.zoom
			radius: Theme.roundingElement
			// Chosen as anything on or picked is: a tint and its edge, one width.
			color: chosen ? Theme.tint() : Theme.bgHover
			border.width: Theme.hairline
			border.color: chosen ? Theme.tintBorder() : Theme.border
			z: dragging ? 2 : chosen ? 1 : 0

			Column {
				anchors.left: parent.left
				anchors.top: parent.top
				anchors.margins: 10
				width: parent.width - 20
				spacing: 2

				StyledText {
					width: parent.width
					text: screen.modelData.name
					font.bold: true
					color: screen.chosen ? Theme.accentBlue : Theme.textMain
					elide: Text.ElideRight
				}

				StyledText {
					width: parent.width
					visible: screen.modelData.label !== screen.modelData.name
					text: screen.modelData.label
					font.pixelSize: Theme.fontSizeTiny
					color: Theme.textDim
					elide: Text.ElideRight
				}
			}

			StyledText {
				anchors.left: parent.left
				anchors.bottom: parent.bottom
				anchors.margins: 10
				text: screen.modelData.w + "×" + screen.modelData.h + " at " + screen.logicalX + ", " + screen.logicalY
				tabular: true
				font.pixelSize: Theme.fontSizeTiny
				color: Theme.textDim
			}

			MouseArea {
				anchors.fill: parent
				cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor
				onPressed: mouse => {
					root.selected = screen.index;
					var pt = mapToItem(root, mouse.x, mouse.y);
					root.drag = {
						i: screen.index,
						sx: pt.x,
						sy: pt.y,
						origX: screen.modelData.x,
						origY: screen.modelData.y,
						x: screen.modelData.x,
						y: screen.modelData.y,
						box: root.box,
						moved: false
					};
				}
				onPositionChanged: mouse => {
					if (!pressed || !root.drag || root.drag.i !== screen.index)
						return;
					var pt = mapToItem(root, mouse.x, mouse.y);
					var dxPx = pt.x - root.drag.sx;
					var dyPx = pt.y - root.drag.sy;
					if (!root.drag.moved && Math.hypot(dxPx, dyPx) < root.dragThresholdPx)
						return;
					var p = root.snapped(
						screen.index,
						root.drag.origX + dxPx / root.zoom,
						root.drag.origY + dyPx / root.zoom
					);
					if (!root.drag.moved || p.x !== root.drag.x || p.y !== root.drag.y)
						root.drag = Object.assign({}, root.drag, { x: p.x, y: p.y, moved: true });
				}
				onReleased: {
					var cur = root.drag;
					root.drag = null;
					if (cur && cur.moved && (cur.x !== cur.origX || cur.y !== cur.origY))
						root.place(screen.index, cur.x, cur.y);
				}
				onCanceled: root.drag = null
			}
		}
	}

	StyledText {
		anchors.left: parent.left
		anchors.right: buttons.visible ? buttons.left : parent.right
		anchors.rightMargin: 12
		anchors.verticalCenter: buttons.verticalCenter
		horizontalAlignment: buttons.visible ? Text.AlignLeft : Text.AlignHCenter
		elide: Text.ElideRight
		text: root.draft.length < 2 ? "One screen: nothing to arrange"
			: root.apart ? "A screen touches none of the others: the pointer can't reach it"
			: "←↑↓→: move · Tab: next screen · Drag with the mouse · Enter: apply · Esc: cancel"
		font.pixelSize: Theme.fontSizeTiny
		color: root.apart ? Theme.warning : Theme.textDim
	}

	Row {
		id: buttons
		anchors.right: parent.right
		anchors.bottom: parent.bottom
		spacing: 8
		visible: root.dirty

		TextButton {
			text: "Cancel"
			onClicked: root.cancelRequested()
		}

		TextButton {
			primary: true
			text: "Apply"
			enabled: !root.apart
			opacity: enabled ? 1 : 0.45
			onClicked: root.applyRequested()
		}
	}
}
