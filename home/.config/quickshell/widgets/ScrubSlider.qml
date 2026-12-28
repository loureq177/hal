import ".."
import QtQuick

// Interactive scrub track with animated fill, optional thumb, and pointer drag.
Item {
	id: root

	property real fraction: 0
	property color accentColor: Theme.accentBlue
	property int trackHeight: 10
	property bool hoverExpands: false
	property bool expandOnHighlight: false
	property bool bordered: false
	property bool showThumb: true
	property int thumbSize: 16
	property real pressedThumbScale: 1.18
	property real hoverThumbScale: 1.08
	property bool highlighted: false
	property bool interactive: true
	property int animDuration: Theme.animFast
	property int trackOffsetY: 0
	property int hitPaddingY: 0
	readonly property real clamped: Math.max(0, Math.min(1, fraction))
	readonly property bool pressed: area.pressed
	readonly property bool hovered: area.containsMouse
	readonly property alias trackItem: track

	signal scrubStarted()
	signal scrubbed(real fraction)

	function _emit(x: real): void {
		if (width > 0)
			scrubbed(Math.max(0, Math.min(1, x / width)));
	}

	Rectangle {
		id: track
		anchors.left: parent.left
		anchors.right: parent.right
		y: Math.round((parent.height - height) / 2) + root.trackOffsetY
		height: (root.pressed || (root.hoverExpands && root.hovered) || (root.expandOnHighlight && root.highlighted))
			? root.trackHeight + 2 : root.trackHeight
		radius: height / 2
		color: Theme.track
		border.color: root.bordered ? (root.hovered || root.pressed ? Theme.tileBorderHover : Theme.tileBorder) : "transparent"
		border.width: root.bordered ? Theme.hairline : 0
		clip: true

		Behavior on height { NumberAnimation { duration: Theme.animFast } }
		Behavior on border.color { ColorAnimation { duration: Theme.animFast } }

		Rectangle {
			anchors.left: parent.left
			anchors.top: parent.top
			anchors.bottom: parent.bottom
			width: parent.width * root.clamped
			radius: parent.radius
			color: root.accentColor

			Behavior on width {
				enabled: !root.pressed
				NumberAnimation { duration: root.animDuration; easing.type: Easing.OutCubic }
			}
			Behavior on color { ColorAnimation { duration: Theme.animFast } }
		}
	}

	Rectangle {
		visible: root.showThumb
		anchors.verticalCenter: track.verticalCenter
		x: Math.max(0, Math.min(root.width - width, root.width * root.clamped - width / 2))
		width: root.thumbSize
		height: root.thumbSize
		radius: root.thumbSize / 2
		scale: root.pressed ? root.pressedThumbScale : (root.hovered || root.highlighted) ? root.hoverThumbScale : 1.0
		color: Theme.textStrong
		border.color: root.accentColor
		border.width: 2

		Behavior on x {
			enabled: !root.pressed
			NumberAnimation { duration: root.animDuration; easing.type: Easing.OutCubic }
		}
		Behavior on scale { NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic } }
		Behavior on border.color { ColorAnimation { duration: Theme.animFast } }
	}

	MouseArea {
		id: area
		anchors.fill: parent
		anchors.topMargin: -root.hitPaddingY
		anchors.bottomMargin: -root.hitPaddingY
		enabled: root.interactive
		hoverEnabled: true
		cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
		preventStealing: true
		onPressed: mouse => {
			root.scrubStarted();
			root._emit(mouse.x);
		}
		onPositionChanged: mouse => {
			if (pressed)
				root._emit(mouse.x);
		}
	}
}
